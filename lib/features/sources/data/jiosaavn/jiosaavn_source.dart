import 'package:looper_player/features/library/domain/models/models.dart';
import 'package:looper_player/features/sources/data/jiosaavn/jiosaavn_api.dart';
import 'package:looper_player/features/sources/domain/music_source.dart';
import 'package:looper_player/features/sources/domain/source_config.dart';
import 'package:looper_player/features/sources/domain/stream_format.dart';

/// Built-in JioSaavn source: 96 / 160 / 320 kbps AAC, no login (`docs/lossless/19`).
class JioSaavnSource implements MusicSource {
  JioSaavnSource({required this.config, JioSaavnApi? api})
    : _api = api ?? JioSaavnApi();

  final SourceConfig config;
  final JioSaavnApi _api;

  // Search rows carry the media template, so stream() skips song.getDetails.
  final _tracks = <String, JioSaavnTrack>{};

  @override
  String get configId => config.id;

  @override
  SourceKind get kind => SourceKind.jiosaavn;

  @override
  String get displayName => config.label;

  @override
  Future<SourceHealth> health() async {
    try {
      final rows = await _api.search('test', limit: 1);
      return rows.isEmpty
          ? const HealthUnreachable('no results')
          : const HealthOk('320 kbps AAC');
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
    // Second pass with the primary artist only: JioSaavn's search misses
    // "A, B & C Title" queries that "A Title" finds.
    if (rows.isEmpty && target != null && target.artist.isNotEmpty) {
      final primary = target.artist
          .split(RegExp(r'\s*(?:,|&| x | feat\.? | ft\.? )\s*'))
          .first;
      if (primary != target.artist) {
        rows = await _api.search('$primary ${target.title}', limit: limit);
      }
    }
    for (final r in rows) {
      _tracks[r.id] = r;
    }
    while (_tracks.length > 256) {
      _tracks.remove(_tracks.keys.first);
    }
    return [
      for (final r in rows)
        Song()
          ..path = SourcePath.format(configId, r.id)
          ..title = r.title
          ..artist = r.artist.isEmpty ? null : r.artist
          ..album = r.album
          ..duration = r.durationSec == null ? null : r.durationSec! * 1000
          ..artPath = r.artUrl
          ..dateAdded = DateTime.now(),
    ];
  }

  @override
  Future<SourceStream?> stream(String trackId, StreamRequest request) async {
    final track = _tracks[trackId] ?? await _api.details(trackId);
    if (track == null) return null;
    _tracks[trackId] = track;

    var kbps = JioSaavnApi.kbpsFor(request);
    if (kbps == 320 && !track.has320) kbps = 160;
    final url = JioSaavnApi.variantUrl(track.mediaTemplate, kbps);
    if (url == null || !await _api.isPlayable(url)) return null;

    return SourceStream(
      url,
      format: StreamFormat(
        codec: 'aac',
        kbps: kbps,
        sampleRateHz: 44100,
        channels: 2,
      ),
      durationSec: track.durationSec,
    );
  }
}
