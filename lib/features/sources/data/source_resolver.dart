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
  static const ytBudget = Duration(seconds: 8);
  static const srcBudget = Duration(seconds: 10);
  static const downloadBudget = Duration(seconds: 20);

  /// How much longer a play waits for FLAC once a lossy hit is in hand:
  /// Monochrome answers in ~3.7 s warm (search 1.5 s + probe 2.2 s, measured
  /// 2026-12-07); a failing one used to hold the song for all of [ytBudget].
  static const lossyGrace = Duration(seconds: 4);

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
    // A forced source that fails goes back to automatic choice.
    if (configId != null && _forced[songPath] == configId) {
      _forced.remove(songPath);
    }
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

  /// "Play from": the source the user forced for a song, this session.
  final _forced = <String, String>{};

  String? forcedConfigFor(String songPath) => _forced[songPath];

  /// Every active source that has [song], for the "Play from" list. YouTube
  /// is not searched for a `yt:` song: it is that song's own source.
  Future<List<AlternativeSourceHit>> findAlternatives(Song song) async {
    final req = await requestForNow();
    final target = MatchTarget.fromSong(song);
    final own = SourcePath.parse(song.path);
    final active = await SourceRegistry.instance.activeSources();
    final found = await Future.wait([
      for (final src in active)
        if (!(song.isOnline && src.configId == SourceConfig.youtubeId))
          () async {
            try {
              final stream = await _streamFrom(src, song, own, target, req)
                  .timeout(srcBudget);
              return stream == null
                  ? null
                  : AlternativeSourceHit(
                      configId: src.configId,
                      label: src.displayName,
                      stream: stream,
                    );
            } catch (_) {
              return null;
            }
          }(),
    ]);
    final hits = found.whereType<AlternativeSourceHit>().toList();
    _alternatives[song.path] = hits;
    return hits;
  }

  /// [src]'s stream for [song]: by id from its own source, else by matching.
  Future<SourceStream?> _streamFrom(
    MusicSource src,
    Song song,
    ({String configId, String trackId})? own,
    MatchTarget target,
    StreamRequest req,
  ) async {
    if (own != null && own.configId == src.configId) {
      final s = await src.stream(own.trackId, req);
      return s?.copyWith(configId: src.configId);
    }
    return matchAndStream(src, target, req);
  }

  /// Forces [configId] for [song] until the session ends or it fails.
  /// [hit] is its already-found stream; YouTube for a `yt:` song needs none.
  void forceSource(Song song, String configId, {SourceStream? hit}) {
    _failed.removeWhere((f) => f.$1 == song.path);
    _forced[song.path] = configId;
    if (hit != null) {
      _choices[song.path] = _ChosenStream(hit, DateTime.now(), 'forced');
    } else {
      _choices.remove(song.path);
    }
  }

  /// Back to automatic choice for [songPath].
  void clearForce(String songPath) {
    _forced.remove(songPath);
    _choices.remove(songPath);
  }

  /// The forced source's playable, or null when none is forced (or it no
  /// longer has the song, which drops the force).
  Future<PlayableSource?> _forcedPlayable(Song song, bool allowNetwork) async {
    final id = _forced[song.path];
    if (id == null) return null;
    if (id == SourceConfig.youtubeId && song.isOnline) {
      _activeConfigForSong[song.path] = id;
      return OnlinePlayback.sourceFor(song, allowNetwork: allowNetwork);
    }
    var chosen = _choices[song.path];
    if (chosen == null ||
        chosen.stream.configId != id ||
        DateTime.now().difference(chosen.at) >= _choiceTtl) {
      if (!allowNetwork) return null;
      final src = (await SourceRegistry.instance.activeSources())
          .where((s) => s.configId == id)
          .firstOrNull;
      final req = await requestForNow();
      final stream = src == null
          ? null
          : await _streamFrom(
              src,
              song,
              SourcePath.parse(song.path),
              MatchTarget.fromSong(song),
              req,
            );
      if (stream == null) {
        _forced.remove(song.path);
        return null;
      }
      chosen = _ChosenStream(stream, DateTime.now(), req.tierKey);
      _choices[song.path] = chosen;
    }
    _activeConfigForSong[song.path] = id;
    return _toPlayable(song, chosen.stream);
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
    if (!isVideo) {
      final forced = await _forcedPlayable(song, allowNetwork);
      if (forced != null) return forced;
    }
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
        // A choice made by [warm] was never cached; single-flight, so cheap.
        _maybeCache(song.path, req, cachedChoice.stream);
        return _fromFileOrStream(song, req, cachedChoice.stream);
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
        final above = await _aboveYouTube(song.path);
        if (above.isNotEmpty) {
          final pick = await bestAcross(
            above,
            MatchTarget.fromSong(song),
            req,
            ytBudget,
            songPathForAlternatives: song.path,
            graceAfterHit: lossyGrace,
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

  /// Active sources ranked above YouTube that can beat it for [songPath].
  Future<List<MusicSource>> _aboveYouTube(String songPath) async {
    final active = await SourceRegistry.instance.activeSources();
    final ytIdx = active.indexWhere(
      (src) => src.configId == SourceConfig.youtubeId,
    );
    return (ytIdx == -1 ? active : active.sublist(0, ytIdx))
        .where(
          (src) =>
              SourceRegistry.canBeatYouTube(src.kind) &&
              !_failed.contains((songPath, src.configId)),
        )
        .toList();
  }

  /// What a download of the `yt:` [song] should save, so the file is what
  /// plays (FLAC stays FLAC): the current pick, else a fresh search of the
  /// sources above YouTube. Null means download from YouTube.
  Future<SourceStream?> downloadStream(Song song) async {
    if (_forced[song.path] == SourceConfig.youtubeId) return null;
    final chosen = _choices[song.path];
    if (chosen != null &&
        DateTime.now().difference(chosen.at) < _choiceTtl &&
        chosen.stream.transport == StreamTransport.progressive &&
        !_failed.contains((song.path, chosen.stream.configId ?? ''))) {
      return chosen.stream;
    }
    final s = SourceSettingsNotifier.current;
    if (!s.substituteYoutube ||
        !SourceRegistry.instance.hasBetterAboveYouTube) {
      return null;
    }
    final req = await requestForNow();
    if (req is CappedRequest) return null;
    final pick = await bestAcross(
      await _aboveYouTube(song.path),
      MatchTarget.fromSong(song),
      req,
      downloadBudget,
    );
    return pick != null &&
            pick.transport == StreamTransport.progressive &&
            _beatsYouTube(pick.format)
        ? pick
        : null;
  }

  /// Picks the source for the upcoming `yt:` [song] ahead of time, so the
  /// skip starts without the search and probe. The probe also wakes
  /// Monochrome's proxy, whose cold first request can 502 after ~7 s.
  Future<void> warm(Song song) async {
    if (!song.isOnline || _forced.containsKey(song.path)) return;
    final s = SourceSettingsNotifier.current;
    if (!s.substituteYoutube ||
        !SourceRegistry.instance.hasBetterAboveYouTube) {
      return;
    }
    final req = await requestForNow();
    if (req is CappedRequest) return;
    final have = _choices[song.path];
    if (have != null &&
        have.tierKey == req.tierKey &&
        DateTime.now().difference(have.at) < _choiceTtl) {
      return;
    }
    if (await SourceCache.instance.cachedPath(song.path, req.tierKey) !=
        null) {
      return;
    }
    try {
      final pick = await bestAcross(
        await _aboveYouTube(song.path),
        MatchTarget.fromSong(song),
        req,
        srcBudget,
      );
      if (pick != null && _beatsYouTube(pick.format)) {
        _choices[song.path] = _ChosenStream(pick, DateTime.now(), req.tierKey);
      }
    } catch (e) {
      LoggerHelper.write('SourceResolver: warm failed for ${song.path}', e);
    }
  }

  /// A lossy pick for a lossless ask is filed as 'high', so the next
  /// lossless play still looks for a real lossless copy.
  static String _cacheTier(StreamRequest req, SourceStream stream) =>
      req is LosslessRequest && stream.format.isLossless != true
      ? const BestRequest().tierKey
      : req.tierKey;

  /// A remembered pick, opened from its downloaded copy when there is one.
  Future<PlayableSource> _fromFileOrStream(
    Song song,
    StreamRequest req,
    SourceStream stream,
  ) async {
    final file = await SourceCache.instance.cachedPath(
      song.path,
      _cacheTier(req, stream),
    );
    if (file == null) return _toPlayable(song, stream);
    AudioAnalyzer.setOnlineSource(song.path, file: file);
    return PlayableSource(file);
  }

  /// Whether [song] would play from a file in the source cache right now.
  Future<bool> isDownloaded(Song song) async {
    final req = await requestForNow();
    final stream = _choices[song.path]?.stream;
    final tiers = {req.tierKey, if (stream != null) _cacheTier(req, stream)};
    for (final tier in tiers) {
      if (await SourceCache.instance.cachedPath(song.path, tier) != null) {
        return true;
      }
    }
    return false;
  }

  /// Downloads the stream the upcoming [song] will play, so it opens from
  /// the phone. A `yt:` song without a better source than YouTube is left
  /// to `OnlineCache`.
  Future<void> preload(Song song) async {
    if (_forced.containsKey(song.path)) return;
    final req = await requestForNow();
    if (await SourceCache.instance.cachedPath(song.path, req.tierKey) !=
        null) {
      return;
    }
    if (song.isOnline) {
      await warm(song);
    } else {
      final source = await forSource(song);
      if (!source.streamed) return;
    }
    final stream = _choices[song.path]?.stream;
    if (stream == null) return;
    await SourceCache.instance.download(
      song.path,
      _cacheTier(req, stream),
      stream,
    );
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
    final forced = await _forcedPlayable(song, allowNetwork);
    if (forced != null) return forced;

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
      return _fromFileOrStream(song, req, cachedChoice.stream);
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
    // Monochrome's proxy can't keep one FLAC stream at bitrate (bursts and
    // 20-30 s gaps, measured 2026-12-07); a second full copy of the same
    // track halves what mpv gets and the song stops and starts.
    if (stream.configId == SourceConfig.monochromeId) return;
    unawaited(() async {
      // Give the active mpv stream the network first (playback-principles):
      // starting a second download at t=0 starves cold-TTFB proxies like
      // Monochrome and trips the playback stall timer.
      await Future<void>.delayed(const Duration(seconds: 15));
      if (_activeConfigForSong[songPath] != stream.configId) return;
      if (_failed.contains((songPath, stream.configId ?? ''))) return;
      if (!os.cachePlayedOnMobile && await isNetworkMetered()) return;
      await SourceCache.instance.download(
        songPath,
        _cacheTier(req, stream),
        stream,
      );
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
    Duration? graceAfterHit,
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

    final clock = Stopwatch()..start();
    var timer = Timer(budget, finish);
    var graceStarted = false;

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
            // First usable hit: wait [graceAfterHit] more for a better one,
            // never past [budget].
            if (graceAfterHit != null && !graceStarted && !done) {
              graceStarted = true;
              final left = budget - clock.elapsed;
              if (graceAfterHit < left) {
                timer.cancel();
                timer = Timer(graceAfterHit, finish);
              }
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
