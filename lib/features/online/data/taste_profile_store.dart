import 'dart:async';
import 'dart:isolate';

import 'package:flutter/foundation.dart';
import 'package:isar_community/isar.dart';
import 'package:looper_player/core/services/storage/db_service.dart';
import 'package:looper_player/core/services/storage/local_json_store.dart';
import 'package:looper_player/core/utils/logger_helper.dart';
import 'package:looper_player/features/online/data/taste_profile_engine.dart';
import 'package:looper_player/features/online/data/taste_store.dart';
import 'package:looper_player/features/online/data/online_downloader.dart';
import 'package:looper_player/features/microg/data/account_auth.dart';
import 'package:looper_player/features/online/data/account_data_sync.dart';
import 'package:looper_player/features/online/data/not_interested_store.dart';
import 'package:looper_player/features/online/data/online_settings.dart';
import 'package:looper_player/features/online/data/parsers.dart';

abstract final class TasteProfileStore {
  static const _cacheKey = 'taste_profile_v2';
  static const _hiddenProfilesKey = 'hidden_taste_profiles';
  static const _moodPicksKey = 'taste_mood_picks';
  static const _freshDuration = Duration(hours: 6);
  static const _tag = 'TasteProfileStore';

  /// Plays before the profile relearns, so suggestions follow taste as it
  /// changes instead of hours later.
  static const _playsPerRebuild = 3;

  static int _playEventsSinceLastBuild = 0;
  static TasteProfileSnapshot? _cached;
  static Timer? _rebuildTimer;

  /// Bumped after every rebuild; listeners re-rank what they show.
  static final revision = ValueNotifier<int>(0);

  static void onPlayEventRecorded() {
    _playEventsSinceLastBuild++;
    if (_playEventsSinceLastBuild >= _playsPerRebuild) {
      invalidate();
      // Late enough for the previous song's listened time to be saved.
      _rebuildTimer?.cancel();
      // Root zone: callers sit inside an Isar writeTxn, whose zone would
      // otherwise make the rebuild's queries reuse that closed transaction.
      _rebuildTimer = Zone.root.run(
        () => Timer(const Duration(seconds: 20), () {
          getOrBuild().then(
            (_) {},
            onError: (Object e) {
              LoggerHelper.write('$_tag: background rebuild failed', e);
            },
          );
        }),
      );
    }
  }

  /// Something changed (library scan, hidden profile): the next read
  /// rebuilds instead of reusing the memory or the saved copy.
  static void invalidate() {
    _cached = null;
    _dirty = true;
  }

  static bool _dirty = false;

  static Future<TasteProfileSnapshot> getOrBuild({bool force = false}) async {
    final now = DateTime.now();
    if (_dirty) force = true;

    if (!force &&
        _cached != null &&
        now.difference(_cached!.builtAt) < _freshDuration &&
        !_cached!.isStaleAt(now) &&
        _playEventsSinceLastBuild < _playsPerRebuild) {
      return _cached!;
    }

    if (!force && _playEventsSinceLastBuild < _playsPerRebuild) {
      try {
        final raw = await LocalJsonStore.read(_cacheKey);
        if (raw is Map) {
          final snapshot = TasteProfileSnapshot.fromJson(
            raw.cast<String, dynamic>(),
          );
          if (now.difference(snapshot.builtAt) < _freshDuration &&
              !snapshot.isStaleAt(now)) {
            _cached = snapshot;
            return snapshot;
          }
        }
      } catch (e) {
        LoggerHelper.write('$_tag: cache read failed', e);
      }
    }

    return _rebuild();
  }

  /// A mood chip picked on Home: a stated mood the profile learns from.
  static Future<void> recordMoodPick(String mood) async {
    final raw = await LocalJsonStore.read(_moodPicksKey);
    final picks = [
      ...(raw is List ? raw : const []).whereType<List>(),
      [mood, DateTime.now().millisecondsSinceEpoch],
    ];
    // Old picks have faded to nothing anyway.
    final kept = picks.length > 60 ? picks.sublist(picks.length - 60) : picks;
    await LocalJsonStore.write(_moodPicksKey, kept);
    invalidate();
  }

  static Future<TasteProfileSnapshot> _rebuild() async {
    final isar = DbService.isar;

    final events = await isar.playEvents
        .where()
        .sortByPlayedAtDesc()
        .limit(3000)
        .findAll();

    final songs = await isar.songs.where().findAll();

    final taste = await TasteNotifier.loaded();
    await NotInterestedStore.load();
    final searches = await LocalJsonStore.read('recent_searches');
    final hiddenRaw = await LocalJsonStore.read(_hiddenProfilesKey);
    final moodRaw = await LocalJsonStore.read(_moodPicksKey);
    final hiddenKeys = {
      for (final k in (hiddenRaw is List ? hiddenRaw : const []))
        if (k is String) k,
    };

    // The YouTube Music account's own history, likes and saved albums (synced
    // by AccountDataSync), only while signed in with the account switched on.
    final useAccount =
        AccountAuth.instance.signedIn &&
        OnlineSettingsNotifier.current.useAccount;
    final accHistory = useAccount
        ? await AccountDataSync.getAccountHistory()
        : const <OnlineSong>[];
    final accLikes = useAccount
        ? await AccountDataSync.getAccountFavorites()
        : const <OnlineSong>[];
    final accAlbums = useAccount
        ? await AccountDataSync.getAccountAlbums()
        : const <OnlineCollection>[];
    final accArtists = useAccount
        ? await AccountDataSync.getAccountArtists()
        : const <OnlineCollection>[];
    final likedPaths = {for (final s in accLikes) 'yt:${s.videoId}'};
    final localEventPaths = {for (final e in events) e.songPath};
    final now = DateTime.now();

    final eventDTOs = [
      for (final e in events)
        TastePlayEventDTO(
          songPath: e.songPath,
          songTitle: e.songTitle,
          artist: e.artist,
          genre: e.genre,
          durationMs: e.durationMs,
          listenedMs: e.listenedMs,
          playedAt: e.playedAt,
        ),
      // shortcut: YouTube's history has no play times, only order, so each
      // entry is spaced 30 min back from now; parse its "Today / This week"
      // sections if recency scoring needs to be exact.
      for (final (i, s) in accHistory.indexed)
        if (!localEventPaths.contains('yt:${s.videoId}'))
          TastePlayEventDTO(
            songPath: 'yt:${s.videoId}',
            songTitle: s.title,
            artist: s.artist,
            durationMs: s.durationMs,
            listenedMs: s.durationMs ?? 180000,
            playedAt: now.subtract(Duration(minutes: 30 * (i + 1))),
            estimated: true,
          ),
    ];

    final downloadDirs = await DownloadFolders.all();
    final songDTOs = [
      for (final s in songs)
        TasteSongDTO(
          path: s.path,
          title: s.title,
          artist: s.artist,
          genre: s.genre,
          year: s.year,
          dateAdded: s.dateAdded,
          isFavorite: s.isFavorite || likedPaths.contains(s.path),
          isDownloaded: DownloadFolders.contains(s.path, downloadDirs),
        ),
    ];
    final localPaths = {for (final s in songs) s.path};
    songDTOs.addAll([
      for (final s in accLikes)
        if (!localPaths.contains('yt:${s.videoId}'))
          TasteSongDTO(
            path: 'yt:${s.videoId}',
            title: s.title,
            artist: s.artist,
            year: s.year,
            dateAdded: now,
            isFavorite: true,
          ),
    ]);

    final tasteDTO = TasteInputDTO(
      artists: {
        for (final a in taste.artists) a.name,
        for (final c in accArtists) c.title,
        for (final c in accAlbums) ...c.artists,
      }.toList(),
      genres: taste.genres,
      recentSearches: [
        ...(searches is List ? searches : const []).whereType<String>().take(5),
      ],
      hiddenProfileKeys: hiddenKeys,
      feedback: NotInterestedStore.feedback,
      moodPicks: [
        for (final m in (moodRaw is List ? moodRaw : const []))
          if (m is List && m.length == 2 && m[1] is int)
            (m[0].toString(), DateTime.fromMillisecondsSinceEpoch(m[1] as int)),
      ],
    );

    TasteProfileSnapshot snapshot;
    if (songDTOs.length > 2000) {
      snapshot = await Isolate.run(
        () => computeTasteProfile(eventDTOs, songDTOs, tasteDTO),
      );
    } else {
      snapshot = computeTasteProfile(eventDTOs, songDTOs, tasteDTO);
    }

    _playEventsSinceLastBuild = 0;
    _dirty = false;
    _cached = snapshot;
    revision.value++;

    try {
      await LocalJsonStore.write(_cacheKey, snapshot.toJson());
    } catch (e) {
      LoggerHelper.write('$_tag: cache save failed', e);
    }

    return snapshot;
  }

  static Future<Set<String>> getHiddenProfiles() async {
    final raw = await LocalJsonStore.read(_hiddenProfilesKey);
    return {
      for (final k in (raw is List ? raw : const []))
        if (k is String) k,
    };
  }

  static Future<void> hideProfile(String key) async {
    final set = await getHiddenProfiles();
    if (set.add(key)) {
      await LocalJsonStore.write(_hiddenProfilesKey, set.toList());
      invalidate();
    }
  }

  static Future<void> unhideProfile(String key) async {
    final set = await getHiddenProfiles();
    if (set.remove(key)) {
      await LocalJsonStore.write(_hiddenProfilesKey, set.toList());
      invalidate();
    }
  }

  @visibleForTesting
  static void resetForTesting({TasteProfileSnapshot? snapshot}) {
    _cached = snapshot;
    _playEventsSinceLastBuild = 0;
    _dirty = false;
  }
}
