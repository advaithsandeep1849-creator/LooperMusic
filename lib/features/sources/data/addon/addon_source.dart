import 'package:looper_player/core/utils/logger_helper.dart';
import 'package:looper_player/features/library/domain/models/models.dart';
import 'package:looper_player/features/sources/data/addon/addon_client.dart';
import 'package:looper_player/features/sources/data/addon/addon_models.dart';
import 'package:looper_player/features/sources/data/flac_probe.dart';
import 'package:looper_player/features/sources/data/source_isrc_cache.dart';
import 'package:looper_player/features/sources/data/source_registry.dart';
import 'package:looper_player/features/sources/data/url_policy.dart';
import 'package:looper_player/features/sources/domain/music_source.dart';
import 'package:looper_player/features/sources/domain/source_config.dart';
import 'package:looper_player/features/sources/domain/stream_format.dart';

/// `MusicSource` for a user-added HTTP addon (`docs/lossless/03`, `06`).
class AddonSource implements MusicSource {
  AddonSource({required this.config, required AddonClient client})
    : _client = client;

  final SourceConfig config;
  final AddonClient _client;

  final _rememberedRows = <String, AddonTrack>{};

  @override
  String get configId => config.id;

  @override
  SourceKind get kind => SourceKind.addon;

  @override
  String get displayName => config.label;

  @override
  Future<SourceHealth> health() async {
    if (config.policy?.bitchordAuth == true) {
      return const HealthRejected('Only works with the BitChord app');
    }
    try {
      final policy = await _client.fetchManifest(forceRefresh: true);
      if (policy.bitchordAuth) {
        return const HealthRejected('Only works with the BitChord app');
      }
      if (policy.hasManifest &&
          policy.resources.isNotEmpty &&
          !policy.resources.contains('search')) {
        return const HealthRejected("This addon can't search");
      }
      // Verify search works too (hires-addon puts /health behind auth).
      await _client.search('music');
      if (!policy.hasManifest) {
        return const HealthOk('No manifest · search works');
      }
      final name = policy.name?.isNotEmpty == true ? policy.name! : displayName;
      final ver = policy.version?.isNotEmpty == true
          ? ' v${policy.version}'
          : '';
      return HealthOk('$name$ver');
    } on BitChordOnlyException catch (e) {
      return HealthRejected(e.message);
    } on AddonRejectedException catch (e) {
      return HealthRejected(e.message);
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
    if (config.policy?.bitchordAuth == true) return const [];
    final params = AddonClient.settingsFor(
      config.policy,
      request,
      pickedQuality: config.pickedQuality,
    );
    final rows = await _client.search(
      query,
      params: params,
      title: target?.title,
      artist: target?.artist,
    );
    final songs = <Song>[];
    for (final r in rows.take(limit)) {
      _rememberedRows[r.id] = r;
      if (_rememberedRows.length > 256) {
        _rememberedRows.remove(_rememberedRows.keys.first);
      }
      final song = r.toSong(configId);
      SourceIsrcCache.put(song.path, r.isrc);
      songs.add(song);
    }
    return songs;
  }

  @override
  Future<SourceStream?> stream(String trackId, StreamRequest request) async {
    if (config.policy?.bitchordAuth == true) return null;
    final params = AddonClient.settingsFor(
      config.policy,
      request,
      pickedQuality: config.pickedQuality,
    );

    AddonStreamAnswer? answer;
    try {
      answer = await _client.stream(trackId, params: params);
    } on BitChordOnlyException {
      SourceRegistry.instance.markRejected(configId);
      rethrow;
    } on AddonRejectedException {
      SourceRegistry.instance.markRejected(configId);
      rethrow;
    }

    final remembered = _rememberedRows[trackId];
    var url = answer?.url;
    if (url == null &&
        remembered?.streamURL != null &&
        UrlPolicy.isAllowedStreamUrl(remembered!.streamURL!)) {
      url = remembered.streamURL;
    }
    if (url == null) return null;
    if (answer != null && (answer.encrypted || answer.isAtmos)) {
      LoggerHelper.write(
        '$displayName: refused encrypted/Atmos stream for ${SourcePath.format(configId, trackId)}',
      );
      return null;
    }

    var format = answer?.format ?? const StreamFormat();
    var transport = answer?.transport ?? StreamTransport.progressive;
    var seekable = true;

    // Layer 2 verification (`06`): probe first 64 bytes on LosslessRequest.
    if (request is LosslessRequest &&
        transport == StreamTransport.progressive) {
      final probe = await FlacProbe.probe(url, claimed: format);
      if (probe.rejected) {
        LoggerHelper.write(
          '$displayName: probe rejected ${SourcePath.format(configId, trackId)} (${probe.rejectReason})',
        );
        return null;
      }
      format = probe.format;
      transport = probe.transport;
      seekable = probe.seekable;
    }

    return SourceStream(
      url,
      format: format,
      durationSec: remembered?.durationSec,
      transport: transport,
      seekable: seekable,
    );
  }
}
