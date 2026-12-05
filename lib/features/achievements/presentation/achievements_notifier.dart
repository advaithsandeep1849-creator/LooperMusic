import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:looper_player/core/services/storage/db_service.dart';
import 'package:looper_player/features/analyze/presentation/providers/analyze_notifier.dart';

import '../data/achievements_store.dart';
import '../domain/achievement_models.dart';

class AchievementsState {
  const AchievementsState({
    this.unlocked = const {},
    this.postUpdatePlays = 0,
    this.toastBatch = const [],
  });

  final Map<AchievementId, DateTime> unlocked;
  final int postUpdatePlays;
  final List<AchievementDefinition> toastBatch;

  bool get hasUnlockedAny => unlocked.isNotEmpty;
  int get unlockedCount => unlocked.length;
  int get totalCount => kAllAchievements.length;

  AchievementsState copyWith({
    Map<AchievementId, DateTime>? unlocked,
    int? postUpdatePlays,
    List<AchievementDefinition>? toastBatch,
  }) {
    return AchievementsState(
      unlocked: unlocked ?? this.unlocked,
      postUpdatePlays: postUpdatePlays ?? this.postUpdatePlays,
      toastBatch: toastBatch ?? this.toastBatch,
    );
  }
}

class AchievementsNotifier extends Notifier<AchievementsState> {
  final _store = AchievementsStore.instance;

  @override
  AchievementsState build() {
    _hydrate();
    return const AchievementsState();
  }

  Future<void> _hydrate() async {
    final loaded = await _store.load();
    state = state.copyWith(
      unlocked: loaded.unlocked,
      postUpdatePlays: loaded.postUpdatePlays,
    );
  }

  Future<void> onSongPlayed(Song? song) async {
    final events = ref.read(playEventsProvider).value ?? const <PlayEvent>[];
    final newlyUnlocked = await _store.recordSongPlayed(
      song: song,
      events: events,
    );
    await _syncAfterStore(newlyUnlocked);
  }

  Future<void> onFeatureEarned(AchievementId id) async {
    final newlyUnlocked = await _store.recordFeatureEarned(id);
    await _syncAfterStore(newlyUnlocked);
  }

  Future<void> onPlayerStyleUsed(String styleName) async {
    final newlyUnlocked = await _store.recordPlayerStyle(styleName);
    await _syncAfterStore(newlyUnlocked);
  }

  Future<void> _syncAfterStore(List<AchievementDefinition> newlyUnlocked) async {
    final loaded = await _store.load();
    state = state.copyWith(
      unlocked: loaded.unlocked,
      postUpdatePlays: loaded.postUpdatePlays,
      toastBatch: newlyUnlocked.isNotEmpty ? newlyUnlocked : state.toastBatch,
    );
  }

  Future<void> reload() => _hydrate();

  void dismissToast() {
    if (state.toastBatch.isNotEmpty) {
      state = state.copyWith(toastBatch: const []);
    }
  }
}

final achievementsProvider =
    NotifierProvider<AchievementsNotifier, AchievementsState>(
      AchievementsNotifier.new,
    );
