import 'package:looper_player/features/library/domain/models/models.dart';
import 'package:looper_player/features/online/data/online_api.dart';
import 'package:looper_player/features/online/data/online_settings.dart';
import 'package:looper_player/features/online/data/stream_resolver.dart';
import 'package:looper_player/features/sources/domain/music_source.dart';
import 'package:looper_player/features/sources/domain/source_config.dart';
import 'package:looper_player/features/sources/domain/stream_format.dart';

/// Thin `MusicSource` wrapper around Looper's existing YouTube InnerTube layer.
///
/// Keeps `yt:<videoId>` paths unchanged (`docs/lossless/04`).
class YouTubeSource implements MusicSource {
  const YouTubeSource();

  @override
  String get configId => SourceConfig.youtubeId;

  @override
  SourceKind get kind => SourceKind.youtube;

  @override
  String get displayName => 'YouTube Music';

  @override
  Future<SourceHealth> health() async {
    if (!OnlineSettingsNotifier.current.enabled) {
      return const HealthUnreachable('Online music is turned off');
    }
    return const HealthOk('Built in');
  }

  @override
  Future<List<Song>> search(
    String query, {
    int limit = 25,
    StreamRequest? request,
    MatchTarget? target,
  }) async {
    if (!OnlineSettingsNotifier.current.enabled) return const [];
    final (rows, _) = await OnlineApi.searchSongs(query);
    return rows.take(limit).map((r) => r.toSong()).toList();
  }

  @override
  Future<SourceStream?> stream(String trackId, StreamRequest request) async {
    if (!OnlineSettingsNotifier.current.enabled) return null;
    final q = switch (request) {
      LosslessRequest() || BestRequest() => OnlineQuality.high,
      CappedRequest(:final maxKbps) =>
        maxKbps <= 128 ? OnlineQuality.low : OnlineQuality.normal,
    };
    final pick = await StreamResolver.instance.resolve(trackId, quality: q);
    final mime = pick.mime.toLowerCase();
    final codec = mime.contains('opus')
        ? 'opus'
        : mime.contains('mp4a')
            ? 'aac'
            : mime.contains('vorbis')
                ? 'vorbis'
                : 'aac';
    return SourceStream(
      pick.url,
      userAgent: pick.userAgent,
      loudnessDb: pick.loudnessDb,
      format: StreamFormat(
        codec: codec,
        kbps: pick.bitrate > 0 ? pick.bitrate ~/ 1000 : null,
        sampleRateHz: pick.sampleRate > 0 ? pick.sampleRate : null,
        channels: pick.channels > 0 ? pick.channels : null,
        verified: true,
      ),
    );
  }
}
