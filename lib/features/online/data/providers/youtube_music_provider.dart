import 'dart:io';

import 'package:isar_community/isar.dart';
import 'package:looper_player/core/services/storage/db_service.dart';
import 'package:looper_player/core/utils/logger_helper.dart';
import 'package:looper_player/features/online/data/online_api.dart';
import 'package:looper_player/features/online/data/online_cache.dart';
import 'package:looper_player/features/online/data/online_downloader.dart';
import 'package:looper_player/features/online/data/online_settings.dart';
import 'package:looper_player/features/online/data/parsers.dart';
import 'package:looper_player/features/online/domain/audio_source_provider.dart';
import 'package:looper_player/features/playback/data/lyrics_cache.dart';
import 'package:looper_player/features/playback/data/lyrics_fetcher.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';

/// Wraps Looper's existing YouTube Music InnerTube downloader behind
/// [AudioSourceProvider] without altering its runtime behavior.
class YouTubeMusicProvider implements AudioSourceProvider {
  const YouTubeMusicProvider();

  static const _tag = 'YouTubeMusicProvider';

  @override
  String get id => 'ytmusic';

  @override
  String get displayName => 'YouTube Music';

  @override
  Set<AudioFormat> get supportedFormats => const {AudioFormat.aac};

  @override
  bool get supportsIsrcSearch => false;

  @override
  bool get requiresAuth => false;

  @override
  Future<SourceMatch?> resolveMatch(
    RecordingQuery query,
    CancellationToken cancel,
  ) async {
    final videoId = query.videoId;
    if (videoId == null || videoId.isEmpty) return null;
    if (cancel.isCancelled) return null;
    return SourceMatch(
      providerId: id,
      sourceTrackId: videoId,
      format: AudioFormat.aac,
      title: query.title,
      artist: query.artist,
      album: query.album,
      durationMs: query.durationMs,
      year: query.year,
      thumbnail: query.thumbnail,
    );
  }

  @override
  Future<SourceDownloadResult> download(
    SourceMatch match,
    File partialFile, {
    int resumeFromByte = 0,
    required void Function(double progress) onProgress,
    required CancellationToken cancel,
  }) async {
    final videoId = match.sourceTrackId;
    final settings = OnlineSettingsNotifier.current;
    final listed = OnlineSong(
      videoId: videoId,
      title: match.title,
      artist: match.artist,
      album: match.album,
      durationMs: match.durationMs,
      thumbnail: match.thumbnail,
      year: match.year,
    );

    // Only an M4A takes tags, so a WebM copy in the cache is not reused.
    final downloadedPath = await OnlineCache.instance.download(
      videoId,
      song: listed.toSong(),
      automatic: false,
      mp4Only: true,
      quality: settings.downloadQuality,
      onProgress: (p) => onProgress(p * 0.65),
    );
    if (downloadedPath == null || !await File(downloadedPath).exists()) {
      throw Exception('no M4A stream could be downloaded');
    }
    if (cancel.isCancelled) {
      throw const DownloadCancelledException();
    }
    await File(downloadedPath).copy(partialFile.path);
    if (cancel.isCancelled) {
      throw const DownloadCancelledException();
    }
    onProgress(0.65);

    // Fuller credits: album tracks name their album and year in `next`.
    final isar = DbService.isar;
    final onlineRow = await isar.songs
        .filter()
        .pathEqualTo('yt:$videoId')
        .findFirst();
    final info = mergeDownloadInfo(listed, await _details(videoId), onlineRow);

    var lyrics = onlineRow?.lyrics;
    if (lyrics == null ||
        lyrics.isEmpty ||
        lyrics == LyricsFetcher.notFound) {
      final s = onlineRow ?? listed.toSong();
      lyrics = await LyricsCache.get(
        LyricsFetcher.cleanArtist(s),
        LyricsFetcher.cleanTitle(s),
      );
      if (lyrics == LyricsFetcher.notFound) lyrics = null;
    }

    final cover = await downloadCover(videoId, info.thumbnail);
    final artPath = cover == null ? null : await _saveCover(videoId, cover);
    onProgress(0.8);

    return SourceDownloadResult(
      partialFile: partialFile,
      format: AudioFormat.aac,
      sourceProvider: id,
      originalFormat: 'm4a',
      provenanceStatus: 'lossy',
      verificationStatus: 'unchecked',
      title: info.title,
      artist: info.artist,
      album: info.album,
      durationMs: info.durationMs,
      year: info.year,
      thumbnail: info.thumbnail,
      artPath: artPath,
      coverBytes: cover?.bytes,
      coverMimeType: cover?.mimeType,
      lyrics: lyrics,
    );
  }

  static Future<OnlineSong?> _details(String id) async {
    try {
      return await OnlineApi.details(id).timeout(const Duration(seconds: 10));
    } catch (e) {
      LoggerHelper.write('$_tag: song details failed', e);
      return null;
    }
  }

  /// Kept with the scanner's covers, so the library shows it at once.
  static Future<String?> _saveCover(String id, Cover cover) async {
    try {
      final dir = Directory(
        p.join((await getApplicationSupportDirectory()).path, 'album_art'),
      );
      await dir.create(recursive: true);
      final ext = cover.mimeType == 'image/png' ? 'png' : 'jpg';
      final file = File(p.join(dir.path, 'online_$id.$ext'));
      await file.writeAsBytes(cover.bytes);
      return file.path;
    } catch (e) {
      LoggerHelper.write('$_tag: cover save failed', e);
      return null;
    }
  }
}
