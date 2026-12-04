import 'package:looper_player/features/library/domain/models/models.dart';
import 'package:looper_player/features/sources/data/source_isrc_cache.dart';
import 'package:looper_player/features/sources/data/subsonic/subsonic_api.dart';
import 'package:looper_player/features/sources/domain/music_source.dart';
import 'package:looper_player/features/sources/domain/source_config.dart';
import 'package:looper_player/features/sources/domain/stream_format.dart';

/// Subsonic / OpenSubsonic `MusicSource` implementation (`docs/lossless/04`).
class SubsonicSource implements MusicSource {
  SubsonicSource({
    required this.config,
    required SubsonicApi api,
  }) : _api = api;

  final SourceConfig config;
  final SubsonicApi _api;

  // Remembers song metadata from search3 so stream() knows the file's format.
  final _formats = <String, ({StreamFormat format, int? durationSec})>{};

  @override
  String get configId => config.id;

  @override
  SourceKind get kind => SourceKind.subsonic;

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
    final rows = await _api.search3(query, songCount: limit);
    final songs = <Song>[];
    for (final r in rows) {
      final fmt = r.toStreamFormat();
      _formats[r.id] = (format: fmt, durationSec: r.durationSec);
      if (_formats.length > 256) _formats.remove(_formats.keys.first);

      final path = SourcePath.format(configId, r.id);
      SourceIsrcCache.put(path, r.isrc);
      songs.add(
        Song()
          ..path = path
          ..title = r.title
          ..artist = r.artist.isEmpty ? null : r.artist
          ..album = r.album
          ..duration = r.durationSec == null ? null : r.durationSec! * 1000
          ..trackNumber = r.track
          ..year = r.year
          ..genre = r.genre
          ..artPath = r.coverArtId == null
              ? null
              : _api.coverArtUrl(r.coverArtId!)
          ..dateAdded = DateTime.now(),
      );
    }
    return songs;
  }

  @override
  Future<SourceStream?> stream(String trackId, StreamRequest request) async {
    var cached = _formats[trackId];
    if (cached == null) {
      final info = await _api.getSong(trackId);
      if (info == null) return null;
      cached = (format: info.toStreamFormat(), durationSec: info.durationSec);
      _formats[trackId] = cached;
    }

    return switch (request) {
      LosslessRequest() => SourceStream(
          _api.streamUrl(trackId, format: 'raw'),
          format: cached.format,
          durationSec: cached.durationSec,
          seekable: true,
        ),
      BestRequest() => SourceStream(
          _api.streamUrl(trackId, format: 'raw'),
          format: cached.format,
          durationSec: cached.durationSec,
          seekable: true,
        ),
      CappedRequest(:final maxKbps) => SourceStream(
          _api.streamUrl(trackId, format: 'opus', maxBitRateKbps: maxKbps),
          format: StreamFormat(
            codec: 'opus',
            kbps: maxKbps,
            verified: false,
          ),
          durationSec: cached.durationSec,
          seekable: false,
        ),
    };
  }

  String downloadUrl(String trackId) => _api.downloadUrl(trackId);
}
