import 'package:http/http.dart' as http;
import 'package:looper_player/core/utils/logger_helper.dart';
import 'package:looper_player/features/library/domain/models/models.dart';
import 'package:looper_player/features/sources/data/monochrome/monochrome_api.dart';
import 'package:looper_player/features/sources/data/source_isrc_cache.dart';
import 'package:looper_player/features/sources/domain/music_source.dart';
import 'package:looper_player/features/sources/domain/source_config.dart';

/// Built-in Monochrome source (`docs/lossless/20`): lossless FLAC backed by
/// Looper's [TrackMatcher] (via `SourceResolver`) and `STREAMINFO` / header
/// verification so wrong tracks and non-FLAC responses are rejected.
class MonochromeSource implements MusicSource {
  MonochromeSource({
    required this.config,
    MonochromeApi? api,
    http.Client? probeClient,
  }) : _api = api ?? MonochromeApi(),
       _probeClient = probeClient;

  final SourceConfig config;
  final MonochromeApi _api;
  final http.Client? _probeClient;

  final _tracks = <String, MonochromeTrack>{};

  @override
  String get configId => config.id;

  @override
  SourceKind get kind => SourceKind.monochrome;

  @override
  String get displayName => config.label;

  @override
  Future<SourceHealth> health() async {
    try {
      final ok = await _api.ping();
      return ok
          ? const HealthOk('Lossless FLAC')
          : const HealthUnreachable('Monochrome unreachable');
    } catch (e) {
      return HealthUnreachable(e.toString());
    }
  }

  @override
  Future<List<Song>> search(
    String query, {
    int limit = 25,
    StreamRequest? request,
    MatchTarget? target,
  }) async {
    var rows = await _api.search(query, limit: limit);
    if (rows.isEmpty && target != null && target.artist.isNotEmpty) {
      final primary = target.artist
          .split(RegExp(r'\s*(?:,|&| x | feat\.? | ft\.? )\s*'))
          .first
          .trim();
      if (primary.isNotEmpty && primary != target.artist) {
        rows = await _api.search('$primary ${target.title}', limit: limit);
      }
    }

    final out = <Song>[];
    for (final r in rows) {
      _tracks[r.id] = r;
      while (_tracks.length > 256) {
        _tracks.remove(_tracks.keys.first);
      }
      final song = Song()
        ..path = SourcePath.format(configId, r.id)
        ..title = r.title
        ..artist = r.artist.isEmpty ? null : r.artist
        ..album = r.album
        ..duration = r.durationMs
        ..artPath = r.artUrl
        ..dateAdded = DateTime.now();
      SourceIsrcCache.put(song.path, r.isrc);
      out.add(song);
    }
    return out;
  }

  @override
  Future<SourceStream?> stream(String trackId, StreamRequest request) async {
    if (_api.isRateLimited) return null;
    // Respect low-bandwidth mobile caps: Monochrome only serves full FLAC.
    if (request is CappedRequest) return null;

    final url = _api.streamUrl(trackId);
    final probe = await _api.probeStream(url, client: _probeClient);
    if (probe.rejected) {
      LoggerHelper.write(
        '$displayName: probe rejected ${SourcePath.format(configId, trackId)} '
        '(${probe.rejectReason})',
      );
      return null;
    }
    if (request is LosslessRequest && probe.format.isLossless != true) {
      LoggerHelper.write(
        '$displayName: non-lossless stream ${probe.format.codec} for '
        '${SourcePath.format(configId, trackId)}',
      );
      return null;
    }

    final remembered = _tracks[trackId];
    return SourceStream(
      url,
      userAgent: MonochromeApi.userAgent,
      format: probe.format,
      durationSec: remembered?.durationSec,
      seekable: probe.seekable,
    );
  }
}
