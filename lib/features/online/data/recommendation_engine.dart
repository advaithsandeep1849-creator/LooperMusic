import 'dart:math' as math;

import 'package:isar_community/isar.dart';
import 'package:looper_player/core/services/storage/db_service.dart';
import 'package:looper_player/core/services/storage/local_json_store.dart';
import 'package:looper_player/core/utils/logger_helper.dart';
import 'package:looper_player/features/microg/data/account_auth.dart';
import 'package:looper_player/features/online/data/account_data_sync.dart';
import 'package:looper_player/features/online/data/listening_session.dart';
import 'package:looper_player/features/online/data/not_interested_store.dart';
import 'package:looper_player/features/online/data/online_api.dart';
import 'package:looper_player/features/online/data/online_cache.dart';
import 'package:looper_player/features/online/data/online_downloader.dart';
import 'package:looper_player/features/online/data/online_settings.dart';
import 'package:looper_player/features/online/data/parsers.dart';
import 'package:looper_player/features/online/data/taste_profile_engine.dart';
import 'package:looper_player/features/online/data/taste_profile_store.dart';

/// What the user listens to, built from local data only.
class TasteProfile {
  const TasteProfile({
    required this.topArtists,
    required this.topOnlineIds,
    required this.recentSearches,
    required this.genres,
    this.profiles = const [],
  });

  /// Played and stated artists, alternating, best first.
  final List<String> topArtists;

  /// Video ids of the highest-scoring online songs (radio seeds).
  final List<String> topOnlineIds;
  final List<String> recentSearches;
  final List<String> genres;
  final List<TasteProfileCluster> profiles;

  bool get isEmpty =>
      topArtists.isEmpty &&
      topOnlineIds.isEmpty &&
      recentSearches.isEmpty &&
      genres.isEmpty &&
      profiles.isEmpty;
}

/// The suggestion analyser (docs/online/07-recommendations.md and 13-taste-profiles.md).
abstract final class RecommendationEngine {
  static const _tag = 'RecommendationEngine';

  /// Builds or retrieves the cached taste profile snapshot.
  static Future<TasteProfile> buildProfile({bool force = false}) async {
    final snapshot = await TasteProfileStore.getOrBuild(force: force);
    return TasteProfile(
      topArtists: snapshot.topArtists,
      topOnlineIds: snapshot.topOnlineIds,
      recentSearches: snapshot.recentSearches,
      genres: snapshot.genres,
      profiles: snapshot.profiles,
    );
  }

  /// Songs to append when the queue runs low: YouTube's radio for the
  /// current song first, then songs by top artists, ranked by taste.
  static Future<List<Song>> queueContinuation(
    Song current,
    Set<String> excludePaths, {
    int limit = 10,
  }) async {
    await NotInterestedStore.load();
    final snapshot = await TasteProfileStore.getOrBuild();
    final mood = ListeningSession.mood;
    final results = <OnlineSong>[];

    // Old favourites, as often as the user enjoys meeting them again.
    final comebacks = await _onlineComebacks(snapshot);
    results.addAll(
      comebacks.take(
        mood.wantsFamiliar
            ? limit ~/ 2
            : (limit * snapshot.oldAppetite / 2).round(),
      ),
    );

    int fresh() => results
        .where(
          (s) =>
              !excludePaths.contains(s.path) &&
              !NotInterestedStore.isBlocked(s),
        )
        .length;

    try {
      var seed = current.videoId;
      if (mood.restless) {
        // Next, next, next: more like this is exactly what is not wanted.
        final skipped = {for (final s in mood.recentSkips) s.path};
        seed =
            (snapshot.topOnlineIds
                    .where((id) => !skipped.contains('yt:$id'))
                    .take(5)
                    .toList()
                  ..shuffle())
                .firstOrNull ??
            seed;
        if (mood.wantsNew) results.addAll(await discover(await buildProfile()));
      }
      if (seed == null) {
        // A local song: find it online and use its radio.
        final (found, _) = await OnlineApi.searchSongs(
          '${current.title} ${current.artist ?? ''}'.trim(),
          automatic: true,
        );
        seed = found.firstOrNull?.videoId;
      }
      if (seed != null) {
        // Fan uploads (lyric videos, slowed/lofi edits) are other
        // recordings: their timing breaks album lyrics and they sound off.
        results.addAll(
          (await OnlineApi.radio(
            seed,
            automatic: true,
          )).where((s) => s.videoType != videoTypeFanUpload),
        );
      }
    } catch (e) {
      LoggerHelper.write('$_tag: radio failed', e);
    }

    if (fresh() < limit) {
      for (final artist in (snapshot.topArtists.toList()..shuffle()).take(2)) {
        try {
          final (s, _) = await OnlineApi.searchSongs(
            '$artist songs',
            automatic: true,
          );
          results.addAll(s);
        } catch (_) {}
        if (fresh() >= limit) break;
      }
    }

    if (fresh() < limit &&
        AccountAuth.instance.signedIn &&
        OnlineSettingsNotifier.current.useAccount) {
      final liked = (await AccountDataSync.getAccountFavorites()).toList()
        ..shuffle();
      results.addAll(liked.take(6));
      if (liked.isNotEmpty && fresh() < limit) {
        try {
          results.addAll(
            await OnlineApi.radio(liked.first.videoId, automatic: true),
          );
        } catch (_) {}
      }
    }

    final recentPlays = await _recentSongPaths(days: 3);
    final ranked = _rank(
      results,
      snapshot,
      recent: recentPlays,
      limit: limit * 2,
    );

    final seen = <String>{};
    return ranked
        .where((s) => !excludePaths.contains(s.path) && seen.add(s.videoId))
        .take(limit)
        .map((s) => s.toSong())
        .toList();
  }

  static Future<List<OnlineSong>> _onlineComebacks(
    TasteProfileSnapshot snapshot,
  ) async {
    final paths = snapshot.comebacks.where((p) => p.startsWith('yt:')).toList();
    if (paths.isEmpty) return const [];
    final songs = await DbService.isar.songs
        .filter()
        .anyOf(paths, (q, String p) => q.pathEqualTo(p))
        .findAll();
    return [for (final s in songs..shuffle()) s.toOnlineSong()];
  }

  /// "For you": interleaves radio from a favourite online song, songs by
  /// top artists (or picked genres) and recent searches, then ranks by taste.
  static Future<List<OnlineSong>> forYou(TasteProfile p) async {
    await NotInterestedStore.load();
    final snapshot = await TasteProfileStore.getOrBuild();
    final forYouTraits = snapshot.traitQueries(max: 2);

    final sources = <Future<List<OnlineSong>>>[
      if (p.topOnlineIds.isNotEmpty)
        _safe(
          () => OnlineApi.radio(
            p.topOnlineIds[math.Random().nextInt(
              math.min(3, p.topOnlineIds.length),
            )],
            automatic: true,
          ),
        ),
      // Learned genres, moods and kinds of song ("hindi lofi songs") take
      // artist slots rather than adding requests.
      for (final q in forYouTraits) _songs(q),
      for (final a in p.topArtists.take(5 - forYouTraits.length))
        _songs('$a songs'),
      if (p.topArtists.isEmpty)
        for (final g in p.genres.take(3)) _songs('$g songs'),
      for (final q in p.recentSearches.take(2)) _songs(q),
    ];

    final unranked = _interleave(await Future.wait(sources), 60);
    final recentPlays = await _recentSongPaths(days: 3);

    return _rank(unranked, snapshot, recent: recentPlays, limit: 30);
  }

  /// "Discover": songs the user has not heard, from new releases of their
  /// artists and radios that reach sideways. Known songs are dropped.
  static Future<List<OnlineSong>> discover(TasteProfile p) async {
    await NotInterestedStore.load();
    final snapshot = await TasteProfileStore.getOrBuild();
    final discoverTraits = snapshot.traitQueries(max: 1);

    final known =
        (await DbService.isar.songs
                .filter()
                .pathStartsWith('yt:')
                .pathProperty()
                .findAll())
            .toSet();

    final sources = <Future<List<OnlineSong>>>[
      for (final a in p.topArtists.take(5 - discoverTraits.length))
        _songs('$a latest songs'),
      for (final q in discoverTraits) _songs('new $q'),
      for (final id in p.topOnlineIds.skip(1).take(2))
        _safe(() => OnlineApi.radio(id, automatic: true)),
      for (final g in p.genres.take(2)) _songs('new $g songs'),
      if (p.isEmpty) _songs('new music'),
    ];

    final unranked = _interleave(
      await Future.wait(sources),
      60,
    ).where((s) => !known.contains(s.path)).toList();

    final recentPlays = await _recentSongPaths(days: 3);

    return _rank(unranked, snapshot, recent: recentPlays, limit: 30);
  }

  /// Home shows one shelf per profile ("Mix: Rock", localized "Mix: %s"),
  /// seeded by 2 of its artists plus a radio of its best online song.
  static Future<List<OnlineShelf>> buildMixShelves(
    List<TasteProfileCluster> profiles,
  ) async {
    if (profiles.isEmpty) return const [];
    await NotInterestedStore.load();
    final snapshot = await TasteProfileStore.getOrBuild();
    final recentPlays = await _recentSongPaths(days: 3);

    final shelves = <OnlineShelf>[];

    for (final cluster in profiles) {
      final sources = <Future<List<OnlineSong>>>[
        for (final artist in cluster.topArtists.take(2))
          _songs('$artist songs'),
        if (cluster.topOnlineSeedIds.isNotEmpty)
          _safe(
            () => OnlineApi.radio(
              cluster.topOnlineSeedIds.first,
              automatic: true,
            ),
          ),
      ];

      final unranked = _interleave(await Future.wait(sources), 30);
      final ranked = _rank(unranked, snapshot, recent: recentPlays, limit: 15);

      if (ranked.isNotEmpty) {
        shelves.add(OnlineShelf(cluster.displayTitle, songs: ranked));
      }
    }

    return shelves;
  }

  /// Re-orders already fetched suggestions against the latest profile, with
  /// no network: plays apply to what Home shows right away.
  static Future<List<OnlineSong>> rerank(List<OnlineSong> songs) async {
    if (songs.isEmpty) return songs;
    await NotInterestedStore.load();
    final snapshot = await TasteProfileStore.getOrBuild();
    return _rank(
      songs,
      snapshot,
      recent: await _recentSongPaths(days: 1),
      limit: songs.length,
    );
  }

  /// Songs suggested to add to a YouTube playlist, seeded from the
  /// playlist's own radio/tracks plus the user's YouTube Liked Music & taste.
  static Future<List<OnlineSong>> playlistSuggestions({
    String? playlistId,
    List<OnlineSong> existingSongs = const [],
    int limit = 15,
  }) async {
    await NotInterestedStore.load();
    final snapshot = await TasteProfileStore.getOrBuild();
    final existingIds = {for (final s in existingSongs) s.videoId};
    final pool = <OnlineSong>[];

    final sources = <Future<List<OnlineSong>>>[];
    final rawPl = playlistId != null && playlistId.startsWith('VL')
        ? playlistId.substring(2)
        : playlistId;
    if (rawPl != null && rawPl.isNotEmpty) {
      sources.add(
        _safe(() => OnlineApi.radioPlaylist('RDAMPL$rawPl', automatic: true)),
      );
    }
    if (existingSongs.isNotEmpty) {
      final picks = (existingSongs.toList()..shuffle()).take(2);
      for (final s in picks) {
        sources.add(_safe(() => OnlineApi.radio(s.videoId, automatic: true)));
      }
    } else if (snapshot.topOnlineIds.isNotEmpty) {
      sources.add(
        _safe(
          () => OnlineApi.radio(snapshot.topOnlineIds.first, automatic: true),
        ),
      );
    } else {
      for (final a in snapshot.topArtists.take(2)) {
        sources.add(_songs('$a songs'));
      }
    }

    final fetched = await Future.wait(sources);
    pool.addAll(_interleave(fetched, limit * 3));

    if (AccountAuth.instance.signedIn &&
        OnlineSettingsNotifier.current.useAccount) {
      final favs = (await AccountDataSync.getAccountFavorites()).toList()
        ..shuffle();
      pool.addAll(favs.take(limit));
    }

    final candidates = [
      for (final s in pool)
        if (!existingIds.contains(s.videoId) &&
            s.videoType != videoTypeFanUpload &&
            !NotInterestedStore.isBlocked(s))
          s,
    ];
    final ranked = _rank(
      candidates,
      snapshot,
      recent: await _recentSongPaths(days: 1),
      limit: limit * 2,
    );
    final seen = <String>{};
    return [
      for (final s in ranked)
        if (seen.add(s.videoId)) s,
    ].take(limit).toList();
  }

  /// Builds a fresh queue seeded directly from the user's YouTube Liked Music,
  /// account taste, and radio picks.
  static Future<List<Song>> accountQueueSeed({int limit = 25}) async {
    await NotInterestedStore.load();
    final snapshot = await TasteProfileStore.getOrBuild();
    final pool = <OnlineSong>[];

    if (AccountAuth.instance.signedIn &&
        OnlineSettingsNotifier.current.useAccount) {
      final favs = (await AccountDataSync.getAccountFavorites()).toList()
        ..shuffle();
      pool.addAll(favs.take(10));
      if (favs.isNotEmpty) {
        pool.addAll(
          await _safe(
            () => OnlineApi.radio(favs.first.videoId, automatic: true),
          ),
        );
      }
    }

    final profile = TasteProfile(
      topArtists: snapshot.topArtists,
      topOnlineIds: snapshot.topOnlineIds,
      recentSearches: snapshot.recentSearches,
      genres: snapshot.genres,
      profiles: snapshot.profiles,
    );
    if (pool.length < limit) {
      pool.addAll(await forYou(profile));
    }

    final ranked = _rank(
      pool,
      snapshot,
      recent: await _recentSongPaths(days: 1),
      limit: limit * 2,
    );
    final seen = <String>{};
    return [
      for (final s in ranked)
        if (seen.add(s.videoId)) s.toSong(),
    ].take(limit).toList();
  }

  static List<OnlineSong> _rank(
    List<OnlineSong> songs,
    TasteProfileSnapshot snapshot, {
    required Set<String> recent,
    required int limit,
  }) => rankCandidates(
    songs,
    snapshot,
    recentPaths: recent,
    blockedArtists: NotInterestedStore.blockedArtists,
    hiddenSongs: NotInterestedStore.hiddenSongIds,
    mood: ListeningSession.mood,
    limit: limit,
  );

  static Future<Set<String>> _recentSongPaths({int days = 3}) async {
    try {
      final since = DateTime.now().subtract(Duration(days: days));
      final recent = await DbService.isar.playEvents
          .filter()
          .playedAtGreaterThan(since)
          .songPathProperty()
          .findAll();
      return recent.toSet();
    } catch (_) {
      return const {};
    }
  }

  /// How old a saved background search may be. Home sets it per load:
  /// 6 h normally, 30 min on pull-to-refresh.
  static Duration searchMaxAge = const Duration(hours: 6);

  static const _searchCacheKey = 'rec_search_cache_v1';
  static const _searchCacheMax = 120;
  static Map<String, dynamic>? _searchCache;
  static final _inFlight = <String, Future<List<OnlineSong>>>{};

  /// A background search, answered from disk while fresh: "Artist songs"
  /// and the trait queries barely change in hours, and every request
  /// YouTube sees counts toward its bot check. Searches already running
  /// (For you and a Mix asking for the same artist) are shared.
  static Future<List<OnlineSong>> _songs(String q) {
    final key = q.trim().toLowerCase();
    // One slow search must not hold up the whole Home: wait at most 8 s for
    // it. The search itself keeps running and is saved for the next load.
    return _search(
      key,
      q,
    ).timeout(const Duration(seconds: 8), onTimeout: () => const []);
  }

  static Future<List<OnlineSong>> _search(String key, String q) {
    return _inFlight[key] ??=
        _safe(() async {
          final cache = _searchCache ??= Map<String, dynamic>.from(
            (await LocalJsonStore.read(_searchCacheKey)) as Map? ?? const {},
          );
          final hit = cache[key];
          if (hit is Map && hit['at'] is int) {
            final at = DateTime.fromMillisecondsSinceEpoch(hit['at'] as int);
            if (DateTime.now().difference(at) < searchMaxAge) {
              return [
                for (final s in (hit['s'] as List? ?? const []))
                  ?OnlineSong.fromJson(s),
              ];
            }
          }
          final (songs, _) = await OnlineApi.searchSongs(q, automatic: true);
          cache.remove(key);
          cache[key] = {
            'at': DateTime.now().millisecondsSinceEpoch,
            's': [for (final s in songs) s.toJson()],
          };
          // Oldest first (insertion order): drop from the front.
          while (cache.length > _searchCacheMax) {
            cache.remove(cache.keys.first);
          }
          await LocalJsonStore.write(_searchCacheKey, cache);
          return songs;
          // A block, not `=> remove(key)`: remove returns this very future and
          // whenComplete would wait on it, so the search never finished (Home's
          // endless loading line).
        }).whenComplete(() {
          _inFlight.remove(key);
        });
  }

  /// One refused request empties only its own source.
  static Future<List<OnlineSong>> _safe(
    Future<List<OnlineSong>> Function() f,
  ) async {
    try {
      return await f();
    } catch (e) {
      LoggerHelper.write('$_tag: source failed', e);
      return const [];
    }
  }

  static List<OnlineSong> _interleave(List<List<OnlineSong>> lists, int max) {
    final out = <OnlineSong>[];
    final seen = <String>{};
    for (var i = 0; out.length < max; i++) {
      var any = false;
      for (final l in lists) {
        if (i < l.length) {
          any = true;
          if (seen.add(l[i].videoId)) out.add(l[i]);
        }
      }
      if (!any) break;
    }
    return out.take(max).toList();
  }
}
