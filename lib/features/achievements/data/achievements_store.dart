import 'dart:convert';
import 'dart:io';

import 'package:looper_player/core/services/storage/db_service.dart';
import 'package:path_provider/path_provider.dart';

import '../domain/achievement_models.dart';

class AchievementsStore {
  AchievementsStore._();
  static final AchievementsStore instance = AchievementsStore._();

  static const int requiredPlaysGate = 3;

  ({
    int postUpdatePlays,
    Map<AchievementId, DateTime> unlocked,
    Set<AchievementId> pending,
    Set<String> triedStyles,
  })? _cache;
  bool _historyEvaluatedThisSession = false;

  Future<File> _file() async {
    final dir = await getApplicationSupportDirectory();
    return File('${dir.path}${Platform.pathSeparator}achievements.json');
  }

  Future<({
    int postUpdatePlays,
    Map<AchievementId, DateTime> unlocked,
    Set<AchievementId> pending,
    Set<String> triedStyles,
  })> load({bool forceReload = false}) async {
    if (!forceReload && _cache != null) return _cache!;
    try {
      final file = await _file();
      if (!await file.exists()) {
        _cache = (
          postUpdatePlays: 0,
          unlocked: <AchievementId, DateTime>{},
          pending: <AchievementId>{},
          triedStyles: <String>{},
        );
        return _cache!;
      }
      final raw = await file.readAsString();
      if (raw.trim().isEmpty) {
        _cache = (
          postUpdatePlays: 0,
          unlocked: <AchievementId, DateTime>{},
          pending: <AchievementId>{},
          triedStyles: <String>{},
        );
        return _cache!;
      }
      final decoded = jsonDecode(raw) as Map<String, dynamic>;
      final plays = (decoded['postUpdatePlays'] as num?)?.toInt() ?? 0;

      final unlocked = <AchievementId, DateTime>{};
      final rawUnlocked = decoded['unlocked'] as Map<String, dynamic>? ?? const {};
      for (final entry in rawUnlocked.entries) {
        final id = _parseId(entry.key);
        final dt = DateTime.tryParse(entry.value.toString());
        if (id != null && dt != null) {
          unlocked[id] = dt;
        }
      }

      final pending = <AchievementId>{};
      for (final rawId in (decoded['pending'] as List? ?? const [])) {
        final id = _parseId(rawId.toString());
        if (id != null) pending.add(id);
      }

      final triedStyles = (decoded['triedStyles'] as List? ?? const [])
          .map((e) => e.toString())
          .where((e) => e.isNotEmpty)
          .toSet();

      _cache = (
        postUpdatePlays: plays,
        unlocked: unlocked,
        pending: pending,
        triedStyles: triedStyles,
      );
      return _cache!;
    } catch (_) {
      _cache = (
        postUpdatePlays: 0,
        unlocked: <AchievementId, DateTime>{},
        pending: <AchievementId>{},
        triedStyles: <String>{},
      );
      return _cache!;
    }
  }

  Future<void> _saveState({
    required int postUpdatePlays,
    required Map<AchievementId, DateTime> unlocked,
    required Set<AchievementId> pending,
    required Set<String> triedStyles,
  }) async {
    _cache = (
      postUpdatePlays: postUpdatePlays,
      unlocked: Map<AchievementId, DateTime>.unmodifiable(unlocked),
      pending: Set<AchievementId>.unmodifiable(pending),
      triedStyles: Set<String>.unmodifiable(triedStyles),
    );
    final file = await _file();
    if (!await file.parent.exists()) {
      await file.parent.create(recursive: true);
    }
    await file.writeAsString(
      jsonEncode({
        'postUpdatePlays': postUpdatePlays,
        'unlocked': {
          for (final e in unlocked.entries)
            e.key.name: e.value.toIso8601String(),
        },
        'pending': pending.map((e) => e.name).toList(),
        'triedStyles': triedStyles.toList(),
      }),
    );
  }

  /// Records a song play and enforces the 3-song post-update gate.
  /// Returns newly unlocked achievements (empty while postUpdatePlays < 3).
  Future<List<AchievementDefinition>> recordSongPlayed({
    required Song? song,
    required List<PlayEvent> events,
  }) async {
    final state = await load();

    final plays = state.postUpdatePlays + 1;
    final unlocked = Map<AchievementId, DateTime>.from(state.unlocked);
    final pending = Set<AchievementId>.from(state.pending);
    final triedStyles = Set<String>.from(state.triedStyles);

    if (song != null &&
        (song.path.toLowerCase().endsWith('.flac') ||
            song.originalFormat?.toLowerCase() == 'flac')) {
      pending.add(AchievementId.pureLossless);
    }

    final newlyUnlocked = <AchievementDefinition>[];
    if (plays >= requiredPlaysGate) {
      final earned = <AchievementId>{...pending};
      if (!_historyEvaluatedThisSession || plays == requiredPlaysGate) {
        earned.addAll(evaluatePlayHistory(events));
        _historyEvaluatedThisSession = true;
      } else {
        // Fast O(1) incremental checks on subsequent song changes.
        final now = DateTime.now();
        if (now.hour >= 0 && now.hour < 4) {
          earned.add(AchievementId.nightOwl);
        } else if (now.hour >= 5 && now.hour < 8) {
          earned.add(AchievementId.earlyBird);
        }
        if (events.length >= 100) {
          earned.add(AchievementId.centuryPlays);
        }
      }
      if (triedStyles.length >= 3) {
        earned.add(AchievementId.styleSwitcher);
      }
      final now = DateTime.now();
      for (final id in earned) {
        if (!unlocked.containsKey(id)) {
          unlocked[id] = now;
          newlyUnlocked.add(achievementById(id));
        }
      }
      pending.clear();
    }

    await _saveState(
      postUpdatePlays: plays,
      unlocked: unlocked,
      pending: pending,
      triedStyles: triedStyles,
    );
    return newlyUnlocked;
  }

  /// Records an in-app feature achievement (queued silently until 3 plays).
  Future<List<AchievementDefinition>> recordFeatureEarned(
    AchievementId id,
  ) async {
    final state = await load();

    final unlocked = Map<AchievementId, DateTime>.from(state.unlocked);
    final pending = Set<AchievementId>.from(state.pending);
    final triedStyles = Set<String>.from(state.triedStyles);
    final newlyUnlocked = <AchievementDefinition>[];

    if (unlocked.containsKey(id)) return newlyUnlocked;

    if (state.postUpdatePlays >= requiredPlaysGate) {
      unlocked[id] = DateTime.now();
      newlyUnlocked.add(achievementById(id));
    } else {
      pending.add(id);
    }

    await _saveState(
      postUpdatePlays: state.postUpdatePlays,
      unlocked: unlocked,
      pending: pending,
      triedStyles: triedStyles,
    );
    return newlyUnlocked;
  }

  Future<List<AchievementDefinition>> recordPlayerStyle(String styleName) async {
    final state = await load();
    final triedStyles = Set<String>.from(state.triedStyles)..add(styleName);
    final unlocked = Map<AchievementId, DateTime>.from(state.unlocked);
    final pending = Set<AchievementId>.from(state.pending);
    final newlyUnlocked = <AchievementDefinition>[];

    if (triedStyles.length >= 3 &&
        !unlocked.containsKey(AchievementId.styleSwitcher)) {
      if (state.postUpdatePlays >= requiredPlaysGate) {
        unlocked[AchievementId.styleSwitcher] = DateTime.now();
        newlyUnlocked.add(achievementById(AchievementId.styleSwitcher));
      } else {
        pending.add(AchievementId.styleSwitcher);
      }
    }

    await _saveState(
      postUpdatePlays: state.postUpdatePlays,
      unlocked: unlocked,
      pending: pending,
      triedStyles: triedStyles,
    );
    return newlyUnlocked;
  }

  /// Evaluates all history-based achievements from [events].
  static Set<AchievementId> evaluatePlayHistory(List<PlayEvent> events) {
    final earned = <AchievementId>{};
    if (events.isEmpty) return earned;

    if (events.length >= 100) {
      earned.add(AchievementId.centuryPlays);
    }

    var totalMs = 0;
    final activeDays = <DateTime>{};
    final perDaySongCounts = <String, Map<String, int>>{};
    final perDayArtists = <String, Set<String>>{};

    for (final e in events) {
      final ms = e.listenedMs > 0 ? e.listenedMs : (e.durationMs ?? 0);
      totalMs += ms;

      final dt = e.playedAt;
      final day = DateTime(dt.year, dt.month, dt.day);
      activeDays.add(day);
      final dayKey = '${dt.year}-${dt.month}-${dt.day}';

      if (dt.hour >= 0 && dt.hour < 4) {
        earned.add(AchievementId.nightOwl);
      } else if (dt.hour >= 5 && dt.hour < 8) {
        earned.add(AchievementId.earlyBird);
      }

      if (e.songPath.toLowerCase().endsWith('.flac')) {
        earned.add(AchievementId.pureLossless);
      }

      final songMap = perDaySongCounts.putIfAbsent(dayKey, () => {});
      final songCount = (songMap[e.songPath] ?? 0) + 1;
      songMap[e.songPath] = songCount;
      if (songCount >= 5) {
        earned.add(AchievementId.onRepeat);
      }

      final artist = (e.artist ?? '').trim().toLowerCase();
      if (artist.isNotEmpty && artist != 'unknown' && artist != 'unknown artist') {
        final artistSet = perDayArtists.putIfAbsent(dayKey, () => {});
        artistSet.add(artist);
        if (artistSet.length >= 5) {
          earned.add(AchievementId.sceneHopper);
        }
      }
    }

    final totalHours = totalMs / 3600000.0;
    if (totalHours >= 1) earned.add(AchievementId.hours1);
    if (totalHours >= 24) earned.add(AchievementId.hours24);
    if (totalHours >= 100) earned.add(AchievementId.hours100);
    if (totalHours >= 500) earned.add(AchievementId.hours500);
    if (totalHours >= 1000) earned.add(AchievementId.hours1000);

    final streak = computeLongestStreak(activeDays);
    if (streak >= 3) earned.add(AchievementId.streak3);
    if (streak >= 7) earned.add(AchievementId.streak7);
    if (streak >= 30) earned.add(AchievementId.streak30);
    if (streak >= 90) earned.add(AchievementId.streak90);
    if (streak >= 100) earned.add(AchievementId.streak100);
    if (streak >= 365) earned.add(AchievementId.streak365);

    return earned;
  }

  static int computeLongestStreak(Set<DateTime> activeDays) {
    if (activeDays.isEmpty) return 0;
    final sorted = activeDays.toList()..sort();
    var best = 1;
    var current = 1;
    for (var i = 1; i < sorted.length; i++) {
      if (sorted[i].difference(sorted[i - 1]).inDays == 1) {
        current++;
        if (current > best) best = current;
      } else {
        current = 1;
      }
    }
    return best;
  }

  static AchievementId? _parseId(String raw) {
    for (final v in AchievementId.values) {
      if (v.name == raw) return v;
    }
    return null;
  }

  /// Exports achievements state for Looper's backup/restore.
  Future<Map<String, dynamic>> exportSnapshot() async {
    final state = await load();
    return {
      'postUpdatePlays': state.postUpdatePlays,
      'unlocked': {
        for (final e in state.unlocked.entries)
          e.key.name: e.value.toIso8601String(),
      },
      'pending': state.pending.map((e) => e.name).toList(),
      'triedStyles': state.triedStyles.toList(),
    };
  }

  /// Merges restored achievements from a backup without losing any already
  /// unlocked locally (keeps earliest unlock date per achievement).
  Future<void> importSnapshot(Map<String, dynamic> raw) async {
    final current = await load();
    final mergedUnlocked = Map<AchievementId, DateTime>.from(current.unlocked);
    final rawUnlocked = raw['unlocked'] as Map<String, dynamic>? ?? const {};
    for (final entry in rawUnlocked.entries) {
      final id = _parseId(entry.key);
      final dt = DateTime.tryParse(entry.value.toString());
      if (id != null && dt != null) {
        final existing = mergedUnlocked[id];
        if (existing == null || dt.isBefore(existing)) {
          mergedUnlocked[id] = dt;
        }
      }
    }

    final mergedPending = Set<AchievementId>.from(current.pending);
    for (final item in (raw['pending'] as List? ?? const [])) {
      final id = _parseId(item.toString());
      if (id != null && !mergedUnlocked.containsKey(id)) {
        mergedPending.add(id);
      }
    }

    final mergedStyles = Set<String>.from(current.triedStyles)
      ..addAll(
        (raw['triedStyles'] as List? ?? const [])
            .map((e) => e.toString())
            .where((e) => e.isNotEmpty),
      );

    final importedPlays = (raw['postUpdatePlays'] as num?)?.toInt() ?? 0;
    final mergedPlays = importedPlays > current.postUpdatePlays
        ? importedPlays
        : current.postUpdatePlays;

    await _saveState(
      postUpdatePlays: mergedPlays,
      unlocked: mergedUnlocked,
      pending: mergedPending,
      triedStyles: mergedStyles,
    );
  }
}
