import 'dart:async';

import 'package:looper_player/core/utils/logger_helper.dart';
import 'package:looper_player/features/library/domain/models/models.dart';
import 'package:looper_player/features/online/data/online_playback.dart';
import 'package:looper_player/features/online/data/online_settings.dart';
import 'package:looper_player/features/online/data/stream_resolver.dart';
import 'package:looper_player/features/playback/data/audio_analyzer.dart';
import 'package:looper_player/features/sources/data/source_cache.dart';
import 'package:looper_player/features/sources/data/source_registry.dart';
import 'package:looper_player/features/sources/data/source_settings.dart';
import 'package:looper_player/features/sources/data/track_matcher.dart';
import 'package:looper_player/features/sources/domain/music_source.dart';
import 'package:looper_player/features/sources/domain/source_config.dart';
import 'package:looper_player/features/sources/domain/stream_format.dart';

class _ChosenStream {
  _ChosenStream(this.stream, this.at, this.tierKey);
  final SourceStream stream;
  final DateTime at;

  /// The request tier it was picked for: a Wi-Fi FLAC pick is stale on
  /// mobile data, and a 128 kbps pick is stale once back on Wi-Fi.
  final String tierKey;
}

class AlternativeSourceHit {
  const AlternativeSourceHit({
    required this.configId,
    required this.label,
    required this.stream,
  });

  final String configId;
  final String label;
  final SourceStream stream;
}

/// Resolves `src:` and `yt:` songs across ordered [MusicSource]s (`docs/lossless/05`).
class SourceResolver {
  SourceResolver._();
  static final instance = SourceResolver._();

  static const _choiceTtl = Duration(minutes: 30);
  static const ytBudget = Duration(seconds: 4);
  static const srcBudget = Duration(seconds: 10);
  static const downloadBudget = Duration(seconds: 20);

  /// One source per play (`StreamChoice`), 30-min TTL.
  final _choices = <String, _ChosenStream>{};

  /// One-way fallback (`PlaybackFallback`): `(song.path, configId)` failed this session.
  final _failed = <(String, String)>{};

  /// Remembers alternatives found for the "Play from…" sheet.
  final _alternatives = <String, List<AlternativeSourceHit>>{};

  /// Active configId per song path for quality sheet & failure reporting.
  final _activeConfigForSong = <String, String>{};

  String? activeConfigIdFor(String songPath) => _activeConfigForSong[songPath];
  SourceStream? chosenStreamFor(String songPath) => _choices[songPath]?.stream;
  List<AlternativeSourceHit> alternativesFor(String songPath) =>
      _alternatives[songPath] ?? const [];

  void clearPlayChoice(String songPath) {
    _choices.remove(songPath);
  }

  void markFailed(String songPath, String? configId) {
    _choices.remove(songPath);
    if (configId != null) {
      _failed.add((songPath, configId));
    }
  }

  /// Decides the [StreamRequest] for the current network connection.
  static Future<StreamRequest> requestForNow({
    bool isLosslessOutput = true,
  }) async {
    final s = SourceSettingsNotifier.current;
    final metered = await isNetworkMetered();
    var q = metered ? s.qualityMobile : s.qualityWifi;
    if (q == SourceQuality.lossless &&
        s.losslessOnlyOnLosslessOutputs &&
        !isLosslessOutput) {
      q = SourceQuality.high;
    }
    return switch (q) {
      SourceQuality.lossless => const LosslessRequest(),
      SourceQuality.high => const BestRequest(),
      SourceQuality.low => const CappedRequest(128),
    };
  }

  static PlayableSource _toPlayable(Song song, SourceStream stream) {
    _recordAnalysis(song, stream);
    return PlayableSource(
      stream.url,
      userAgent: stream.userAgent,
      headers: stream.headers,
      streamed: true,
      loudnessDb: stream.loudnessDb,
    );
  }

  static void _recordAnalysis(Song song, SourceStream stream) {
    AudioAnalyzer.setOnlineSource(
      song.path,
      stream: stream.format.toAnalysis(song.duration),
    );
  }

  /// Resolves a `yt:` song: checks sources ranked above YouTube that can beat
  /// it (lossless, or JioSaavn 320 kbps) when enabled and the song is not a
  /// video, else delegates to `OnlinePlayback`. Lossless and lossy candidates
  /// race in one pass; `StreamFormat.isBetter` ranks a lossless hit first.
  Future<PlayableSource> forYouTube(
    Song song, {
    bool allowNetwork = true,
    bool isVideo = false,
  }) async {
    final s = SourceSettingsNotifier.current;
    final req =
        s.substituteYoutube &&
            !isVideo &&
            SourceRegistry.instance.hasBetterAboveYouTube
        ? await requestForNow()
        : null;
    // Under a mobile cap nothing clears `_beatsYouTube`, so don't ask.
    if (req != null && req is! CappedRequest) {
      final cachedChoice = _choices[song.path];
      if (cachedChoice != null &&
          cachedChoice.tierKey == req.tierKey &&
          DateTime.now().difference(cachedChoice.at) < _choiceTtl &&
          !_failed.contains((song.path, cachedChoice.stream.configId ?? ''))) {
        _activeConfigForSong[song.path] =
            cachedChoice.stream.configId ?? SourceConfig.youtubeId;
        return _toPlayable(song, cachedChoice.stream);
      }

      if (OnlineSettingsNotifier.current.preferLocal) {
        final twin = await OnlinePlayback.localTwin(song);
        if (twin != null) {
          AudioAnalyzer.setOnlineSource(song.path, file: twin.path);
          return PlayableSource(twin.path);
        }
      }

      final cachedFile = await SourceCache.instance.cachedPath(
        song.path,
        req.tierKey,
        allowLowerTier: !allowNetwork,
      );
      if (cachedFile != null) {
        AudioAnalyzer.setOnlineSource(song.path, file: cachedFile);
        return PlayableSource(cachedFile);
      }

      if (allowNetwork) {
        final active = await SourceRegistry.instance.activeSources();
        final ytIdx = active.indexWhere(
          (src) => src.configId == SourceConfig.youtubeId,
        );
        final above = (ytIdx == -1 ? active : active.sublist(0, ytIdx))
            .where(
              (src) =>
                  SourceRegistry.canBeatYouTube(src.kind) &&
                  !_failed.contains((song.path, src.configId)),
            )
            .toList();

        if (above.isNotEmpty) {
          final pick = await bestAcross(
            above,
            MatchTarget.fromSong(song),
            req,
            ytBudget,
            songPathForAlternatives: song.path,
          );
          if (pick != null && _beatsYouTube(pick.format)) {
            _choices[song.path] = _ChosenStream(
              pick,
              DateTime.now(),
              req.tierKey,
            );
            _activeConfigForSong[song.path] =
                pick.configId ?? SourceConfig.youtubeId;
            _maybeCache(song.path, req, pick);
            return _toPlayable(song, pick);
          }
        }
      }
    }

    _activeConfigForSong[song.path] = SourceConfig.youtubeId;
    return OnlinePlayback.sourceFor(song, allowNetwork: allowNetwork);
  }

  static bool _beatsYouTube(StreamFormat f) =>
      f.isLossless == true || (f.kbps ?? 0) > 256;

  /// Resolves a `src:<configId>:<trackId>` song.
  Future<PlayableSource> forSource(
    Song song, {
    bool allowNetwork = true,
  }) async {
    final parsed = SourcePath.parse(song.path);
    if (parsed == null) {
      throw StreamUnavailableException('invalid source path');
    }

    if (OnlineSettingsNotifier.current.preferLocal) {
      final twin = await OnlinePlayback.localTwin(song);
      if (twin != null) {
        AudioAnalyzer.setOnlineSource(song.path, file: twin.path);
        return PlayableSource(twin.path);
      }
    }

    final req = await requestForNow();

    final cachedFile = await SourceCache.instance.cachedPath(
      song.path,
      req.tierKey,
      allowLowerTier: !allowNetwork,
    );
    if (cachedFile != null) {
      AudioAnalyzer.setOnlineSource(song.path, file: cachedFile);
      return PlayableSource(cachedFile);
    }

    if (!allowNetwork) {
      throw StreamUnavailableException('offline');
    }

    final cachedChoice = _choices[song.path];
    if (cachedChoice != null &&
        cachedChoice.tierKey == req.tierKey &&
        DateTime.now().difference(cachedChoice.at) < _choiceTtl &&
        !_failed.contains((song.path, cachedChoice.stream.configId ?? ''))) {
      _activeConfigForSong[song.path] =
          cachedChoice.stream.configId ?? parsed.configId;
      return _toPlayable(song, cachedChoice.stream);
    }

    final active = await SourceRegistry.instance.activeSources();
    final pinned = active
        .where(
          (s) =>
              s.configId == parsed.configId &&
              !_failed.contains((song.path, s.configId)),
        )
        .firstOrNull;

    final target = MatchTarget.fromSong(song);

    // Step 3: If lossless requested and pinned can't serve lossless, try higher-ranked lossless sources.
    if (req is LosslessRequest &&
        pinned != null &&
        !pinned.kind.canServeLossless) {
      final pinnedIdx = active.indexOf(pinned);
      final above = active
          .sublist(0, pinnedIdx)
          .where(
            (s) =>
                s.kind.canServeLossless &&
                !_failed.contains((song.path, s.configId)),
          )
          .toList();
      for (final s in above) {
        final hit = await matchAndStream(s, target, req);
        if (hit != null && hit.format.isLossless == true) {
          _choices[song.path] = _ChosenStream(hit, DateTime.now(), req.tierKey);
          _activeConfigForSong[song.path] = s.configId;
          _maybeCache(song.path, req, hit);
          return _toPlayable(song, hit);
        }
      }
    }

    // Step 4: Pinned source directly.
    if (pinned != null) {
      try {
        final stream = await pinned.stream(parsed.trackId, req);
        if (stream != null) {
          final tagged = stream.copyWith(configId: pinned.configId);
          _choices[song.path] = _ChosenStream(
            tagged,
            DateTime.now(),
            req.tierKey,
          );
          _activeConfigForSong[song.path] = pinned.configId;
          _maybeCache(song.path, req, tagged);
          return _toPlayable(song, tagged);
        }
      } catch (e) {
        LoggerHelper.write(
          '${pinned.displayName}: stream failed for ${song.path}',
          e,
        );
      }
    }

    // Step 5: Failover across remaining active sources (including YouTube).
    final others = active
        .where(
          (s) =>
              s.configId != parsed.configId &&
              !_failed.contains((song.path, s.configId)),
        )
        .toList();
    if (others.isNotEmpty) {
      final hit = await bestAcross(
        others,
        target,
        req,
        srcBudget,
        songPathForAlternatives: song.path,
      );
      if (hit != null) {
        _choices[song.path] = _ChosenStream(hit, DateTime.now(), req.tierKey);
        _activeConfigForSong[song.path] =
            hit.configId ?? SourceConfig.youtubeId;
        _maybeCache(song.path, req, hit);
        return _toPlayable(song, hit);
      }
    }

    throw StreamUnavailableException('no source has this song');
  }

  void _maybeCache(String songPath, StreamRequest req, SourceStream stream) {
    final os = OnlineSettingsNotifier.current;
    if (!os.cachePlayed) return;
    unawaited(() async {
      if (!os.cachePlayedOnMobile && await isNetworkMetered()) return;
      // A lossy pick for a lossless ask is filed as 'high', so the next
      // lossless play still looks for a real lossless copy.
      final tier = req is LosslessRequest && stream.format.isLossless != true
          ? const BestRequest().tierKey
          : req.tierKey;
      await SourceCache.instance.download(songPath, tier, stream);
    }());
  }

  Future<SourceStream?> matchAndStream(
    MusicSource source,
    MatchTarget target,
    StreamRequest request,
  ) async {
    final queries = TrackMatcher.queries(target);
    for (final q in queries.take(3)) {
      List<Song> rows;
      try {
        rows = await source.search(
          q,
          limit: 15,
          request: request,
          target: target,
        );
      } catch (e) {
        LoggerHelper.write('${source.displayName}: search failed', e);
        return null;
      }
      final ranked = TrackMatcher.ranked(rows, target);
      var attempts = 0;
      for (final row in ranked) {
        if (attempts >= 3) break;
        attempts++;
        final trackId = row.isOnline
            ? row.videoId
            : SourcePath.parse(row.path)?.trackId;
        if (trackId == null) continue;
        try {
          final stream = await source.stream(trackId, request);
          if (stream == null) continue;
          if (target.durationMs != null && target.durationMs! > 0) {
            final streamDurMs = stream.durationSec != null
                ? stream.durationSec! * 1000
                : row.duration;
            if (streamDurMs != null &&
                streamDurMs > 0 &&
                (streamDurMs - target.durationMs!).abs() > 3000) {
              continue;
            }
          }
          return stream.copyWith(configId: source.configId);
        } catch (e) {
          LoggerHelper.write('${source.displayName}: stream failed', e);
        }
      }
    }
    return null;
  }

  /// Queries [sources] in parallel within [budget], returning the first lossless
  /// stream if [request] is [LosslessRequest], else the best by `StreamFormat.isBetter`.
  Future<SourceStream?> bestAcross(
    List<MusicSource> sources,
    MatchTarget target,
    StreamRequest request,
    Duration budget, {
    String? songPathForAlternatives,
  }) async {
    if (sources.isEmpty) return null;
    final completer = Completer<SourceStream?>();
    final hits = <int, AlternativeSourceHit>{};
    var remaining = sources.length;
    var done = false;

    void finish() {
      if (done) return;
      done = true;
      if (hits.isEmpty) {
        completer.complete(null);
        return;
      }
      if (songPathForAlternatives != null) {
        _alternatives[songPathForAlternatives] = [
          for (var i = 0; i < sources.length; i++)
            if (hits[i] != null) hits[i]!,
        ];
      }
      AlternativeSourceHit? best;
      for (var i = 0; i < sources.length; i++) {
        final h = hits[i];
        if (h == null) continue;
        if (best == null ||
            StreamFormat.isBetter(h.stream.format, best.stream.format)) {
          best = h;
        }
      }
      completer.complete(best?.stream);
    }

    final timer = Timer(budget, finish);

    for (var i = 0; i < sources.length; i++) {
      final idx = i;
      final src = sources[i];
      unawaited(() async {
        try {
          final stream = await matchAndStream(src, target, request);
          if (stream != null) {
            hits[idx] = AlternativeSourceHit(
              configId: src.configId,
              label: src.displayName,
              stream: stream,
            );
            if (request is LosslessRequest &&
                stream.format.isLossless == true) {
              timer.cancel();
              finish();
              return;
            }
          }
        } catch (_) {
        } finally {
          remaining--;
          if (remaining <= 0) {
            timer.cancel();
            finish();
          }
        }
      }());
    }

    return completer.future;
  }
}
