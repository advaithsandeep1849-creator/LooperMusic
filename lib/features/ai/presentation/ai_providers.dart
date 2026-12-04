import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:looper_player/core/services/storage/db_service.dart';
import 'package:looper_player/features/library/presentation/providers/library/library_notifier.dart';

import '../data/ai_client.dart';
import '../data/ai_library_analyzer.dart';
import '../data/ai_playlist_generator.dart';
import '../data/ai_settings_store.dart';
import '../domain/ai_models.dart';

final aiConfigProvider = FutureProvider<AiProviderConfig>((ref) async {
  return AiSettingsStore.instance.loadActiveConfig();
});

final aiTaggedCountProvider = FutureProvider<({int tagged, int total})>((
  ref,
) async {
  final songs = ref.watch(libraryProvider.select((s) => s.songs));
  final offline = songs.where((s) => !s.isOnline).toList();
  final tags = await AiSettingsStore.instance.loadSongTags();
  final tagged = offline.where((s) => tags.containsKey(s.path)).length;
  return (tagged: tagged, total: offline.length);
});

class AiAnalysisProgressState {
  const AiAnalysisProgressState({
    this.isRunning = false,
    this.completed = 0,
    this.total = 0,
    this.error,
    this.lastResultMessage,
  });

  final bool isRunning;
  final int completed;
  final int total;
  final String? error;
  final String? lastResultMessage;

  AiAnalysisProgressState copyWith({
    bool? isRunning,
    int? completed,
    int? total,
    String? error,
    String? lastResultMessage,
  }) {
    return AiAnalysisProgressState(
      isRunning: isRunning ?? this.isRunning,
      completed: completed ?? this.completed,
      total: total ?? this.total,
      error: error,
      lastResultMessage: lastResultMessage,
    );
  }
}

class AiLibraryAnalysisNotifier extends Notifier<AiAnalysisProgressState> {
  bool _cancelled = false;

  @override
  AiAnalysisProgressState build() => const AiAnalysisProgressState();

  void cancel() {
    _cancelled = true;
  }

  Future<void> analyzeOfflineLibrary(List<Song> allSongs) async {
    if (state.isRunning) return;
    _cancelled = false;
    final store = AiSettingsStore.instance;
    final config = await store.loadActiveConfig();
    if (!config.isReady) {
      state = state.copyWith(
        isRunning: false,
        error: 'Configure your AI provider and API key/URL first.',
      );
      return;
    }

    final offlineCount = allSongs.where((s) => !s.isOnline).length;
    state = AiAnalysisProgressState(
      isRunning: true,
      completed: 0,
      total: offlineCount,
    );

    try {
      final apiKey = await store.getApiKey(config.provider);
      final client = AiClientFactory.create(config: config, apiKey: apiKey);
      final analyzer = AiLibraryAnalyzer(store: store);
      final newlyTagged = await analyzer.analyzeUntaggedSongs(
        songs: allSongs,
        client: client,
        isCancelled: () => _cancelled,
        onProgress: (done, total) {
          state = state.copyWith(
            isRunning: true,
            completed: done,
            total: total,
          );
        },
      );
      ref.invalidate(aiTaggedCountProvider);
      state = AiAnalysisProgressState(
        isRunning: false,
        completed: state.total,
        total: state.total,
        lastResultMessage: _cancelled
            ? 'Analysis paused ($newlyTagged new songs saved).'
            : 'Analyzed $newlyTagged new offline songs.',
      );
    } catch (e) {
      ref.invalidate(aiTaggedCountProvider);
      state = AiAnalysisProgressState(
        isRunning: false,
        completed: state.completed,
        total: state.total,
        error: e.toString(),
      );
    }
  }
}

final aiLibraryAnalysisProvider =
    NotifierProvider<AiLibraryAnalysisNotifier, AiAnalysisProgressState>(
      AiLibraryAnalysisNotifier.new,
    );

final aiPlaylistGeneratorProvider = Provider<AiPlaylistGenerator>((ref) {
  return AiPlaylistGenerator();
});
