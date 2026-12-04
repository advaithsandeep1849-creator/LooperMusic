import 'package:looper_player/features/library/domain/models/models.dart';
import 'package:looper_player/features/sources/data/jellyfin/jellyfin_api.dart';
import 'package:looper_player/features/sources/data/source_isrc_cache.dart';
import 'package:looper_player/features/sources/domain/music_source.dart';
import 'package:looper_player/features/sources/domain/source_config.dart';
import 'package:looper_player/features/sources/domain/stream_format.dart';

/// Jellyfin `MusicSource` implementation (`docs/lossless/04`).
class JellyfinSource implements MusicSource {
  JellyfinSource({
    required this.config,
    required JellyfinApi api,
  }) : _api = api;

  final SourceConfig config;
  final JellyfinApi _api;
  final _formats = <String, ({StreamFormat format, int? durationSec})>{};

  @override
  String get configId => config.id;

  @override
  SourceKind get kind => SourceKind.jellyfin;

  @override
  String get displayName => config.label;

  @override
  Future<SourceHealth> health() => _api.ping();

  @override
  Future<List<Song>> search(
    String query, {
    int limit = 25,
    StreamRequest? request,
    MatchTarget? target,
  }) async {
    final rows = await _api.search(query, limit: limit);
    final songs = <Song>[];
    for (final r in rows) {
      final durSec = r.durationMs != null ? r.durationMs! ~/ 1000 : null;
      _formats[r.id] = (format: r.toStreamFormat(), durationSec: durSec);
      if (_formats.length > 256) _formats.remove(_formats.keys.first);

      final path = SourcePath.format(configId, r.id);
      SourceIsrcCache.put(path, r.isrc);
      songs.add(
        Song()
          ..path = path
          ..title = r.name
          ..artist = r.artist.isEmpty ? null : r.artist
          ..album = r.album
          ..duration = r.durationMs
          ..artPath = _api.imageUrl(r.id)
          ..dateAdded = DateTime.now(),
      );
    }
    return songs;
  }

  @override
  Future<SourceStream?> stream(String trackId, StreamRequest request) async {
    final cached = _formats[trackId];
    return switch (request) {
      LosslessRequest() || BestRequest() => SourceStream(
          _api.streamUrl(trackId),
          format: cached?.format ?? const StreamFormat(),
          durationSec: cached?.durationSec,
          seekable: true,
        ),
      CappedRequest(:final maxKbps) => SourceStream(
          _api.streamUrl(trackId, maxBitRateBps: maxKbps * 1000),
          format: StreamFormat(codec: 'opus', kbps: maxKbps, verified: false),
          durationSec: cached?.durationSec,
          seekable: false,
        ),
    };
  }
}
