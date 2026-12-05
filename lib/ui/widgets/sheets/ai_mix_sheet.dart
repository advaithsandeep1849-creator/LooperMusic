import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:looper_player/core/motion/app_routes.dart';
import 'package:looper_player/core/services/haptics/app_haptics.dart';
import 'package:looper_player/core/services/storage/db_service.dart';
import 'package:looper_player/core/theme/app_tokens.dart';
import 'package:looper_player/features/achievements/domain/achievement_models.dart';
import 'package:looper_player/features/achievements/presentation/achievements_notifier.dart';
import 'package:looper_player/features/library/presentation/providers/library/library_notifier.dart';
import 'package:looper_player/features/playback/presentation/providers/playback/playback_notifier.dart';
import 'package:looper_player/features/playlists/data/services/playlist_service.dart';
import 'package:looper_player/ui/android/settings/ai_settings_screen.dart';
import 'package:looper_player/ui/widgets/sheets/app_bottom_sheet.dart';
import 'package:lucide_icons_flutter/lucide_icons.dart';

import 'package:looper_player/features/ai/data/ai_client.dart';
import 'package:looper_player/features/ai/data/ai_settings_store.dart';
import 'package:looper_player/features/ai/domain/ai_models.dart';
import 'package:looper_player/features/ai/presentation/ai_providers.dart';

Future<void> showAiMixSheet(BuildContext context) {
  return showModalBottomSheet<void>(
    context: context,
    useRootNavigator: true,
    isScrollControlled: true,
    backgroundColor: Colors.transparent,
    builder: (_) => AiMixSheet(parentContext: context),
  );
}

class AiMixSheet extends ConsumerStatefulWidget {
  const AiMixSheet({super.key, required this.parentContext});

  final BuildContext parentContext;

  @override
  ConsumerState<AiMixSheet> createState() => _AiMixSheetState();
}

class _AiMixSheetState extends ConsumerState<AiMixSheet> {
  final _promptController = TextEditingController();
  final _refineController = TextEditingController();
  final _playlistNameController = TextEditingController();
  final _customCountController = TextEditingController();

  AiOutputTarget _target = AiOutputTarget.queue;
  bool _targetManuallyChosen = false;
  int? _songCount; // null = Auto
  bool _useCustomCount = false;

  bool _isBusy = false;
  String? _error;
  AiGenerationResult? _result;
  Map<String, SongAiTag> _tags = const {};

  static const _quickPrompts = [
    ('Only Phonk', 'Only phonk tracks, strict match, no unrelated genres'),
    ('High Energy', 'High energy intense workout songs'),
    ('Late Night Chill', 'Calm chill late night vibes'),
    ('Hidden Gems', 'Underrated energetic tracks I rarely play'),
  ];

  @override
  void dispose() {
    _promptController.dispose();
    _refineController.dispose();
    _playlistNameController.dispose();
    _customCountController.dispose();
    super.dispose();
  }

  int? get _effectiveSongCount {
    if (_useCustomCount) {
      final parsed = int.tryParse(_customCountController.text.trim());
      if (parsed != null && parsed > 0) return parsed.clamp(1, 100);
      return null;
    }
    return _songCount;
  }

  void _onPromptChanged(String value) {
    if (_targetManuallyChosen) return;
    final lower = value.toLowerCase();
    if (lower.contains('playlist') && _target != AiOutputTarget.playlist) {
      setState(() => _target = AiOutputTarget.playlist);
    } else if (lower.contains('queue') && _target != AiOutputTarget.queue) {
      setState(() => _target = AiOutputTarget.queue);
    }
  }

  Future<void> _generate({bool isReload = false}) async {
    final prompt = _promptController.text.trim();
    if (prompt.isEmpty) {
      setState(() => _error = 'Describe what you want to listen to.');
      return;
    }

    final store = AiSettingsStore.instance;
    final config = await store.loadActiveConfig();
    if (!config.isReady) {
      setState(
        () => _error =
            'Set up your BYOK provider (Ollama, Groq, Gemini, etc.) in AI Settings first.',
      );
      return;
    }

    setState(() {
      _isBusy = true;
      _error = null;
    });

    try {
      final apiKey = await store.getApiKey(config.provider);
      final client = AiClientFactory.create(config: config, apiKey: apiKey);
      final allSongs = ref.read(libraryProvider).songs;
      final generator = ref.read(aiPlaylistGeneratorProvider);

      final res = await generator.generate(
        prompt: prompt,
        allSongs: allSongs,
        target: _target,
        client: client,
        songCount: _effectiveSongCount,
        isReload: isReload,
      );

      final tags = await store.loadSongTags();
      ref.invalidate(aiTaggedCountProvider);

      if (!mounted) return;
      setState(() {
        _result = res;
        _tags = tags;
        _playlistNameController.text = res.suggestedName;
        _isBusy = false;
      });
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _isBusy = false;
        _error = e.toString();
      });
    }
  }

  Future<void> _refine() async {
    final current = _result;
    final instruction = _refineController.text.trim();
    if (current == null || instruction.isEmpty) return;

    final store = AiSettingsStore.instance;
    final config = await store.loadActiveConfig();
    if (!config.isReady) return;

    setState(() {
      _isBusy = true;
      _error = null;
    });

    try {
      final apiKey = await store.getApiKey(config.provider);
      final client = AiClientFactory.create(config: config, apiKey: apiKey);
      final allSongs = ref.read(libraryProvider).songs;
      final generator = ref.read(aiPlaylistGeneratorProvider);

      final res = await generator.refine(
        current: current,
        refinementInstruction: instruction,
        allSongs: allSongs,
        client: client,
      );

      if (!mounted) return;
      setState(() {
        _result = res;
        _playlistNameController.text = res.suggestedName;
        _refineController.clear();
        _isBusy = false;
      });
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _isBusy = false;
        _error = e.toString();
      });
    }
  }

  Future<void> _pickManualSong() async {
    final current = _result;
    if (current == null) return;

    final offline = ref
        .read(libraryProvider)
        .songs
        .where((s) => !s.isOnline)
        .toList();
    final existingPaths = current.songs.map((s) => s.path).toSet();
    final available = offline
        .where((s) => !existingPaths.contains(s.path))
        .toList();

    final picked = await showModalBottomSheet<Song>(
      context: context,
      useRootNavigator: true,
      isScrollControlled: true,
      backgroundColor: Colors.transparent,
      builder: (_) => AppBottomSheetContainer(
        useBlurBG: true,
        padding: EdgeInsets.zero,
        child: _ManualSongPickerSheet(songs: available),
      ),
    );

    if (picked != null && mounted) {
      setState(() {
        _result = current.copyWith(songs: [...current.songs, picked]);
      });
    }
  }

  Future<void> _applyPlaylist() async {
    final res = _result;
    if (res == null || res.songs.isEmpty) return;
    final name = _playlistNameController.text.trim().isEmpty
        ? res.suggestedName
        : _playlistNameController.text.trim();

    await PlaylistService.createWithSongs(name, res.songs);
    await ref
        .read(achievementsProvider.notifier)
        .onFeatureEarned(AchievementId.personalDj);
    if (!mounted) return;
    Navigator.pop(context);
    ScaffoldMessenger.of(widget.parentContext).showSnackBar(
      SnackBar(
        content: Text('Created playlist "$name" (${res.songs.length} songs)'),
        behavior: SnackBarBehavior.floating,
      ),
    );
  }

  Future<void> _applyQueue({required bool replace}) async {
    final res = _result;
    if (res == null || res.songs.isEmpty) return;

    final playback = ref.read(playbackProvider.notifier);
    if (replace) {
      playback.playExactQueue(res.songs);
    } else {
      for (final song in res.songs) {
        playback.addToQueue(song);
      }
    }
    await ref
        .read(achievementsProvider.notifier)
        .onFeatureEarned(AchievementId.personalDj);

    if (!mounted) return;
    Navigator.pop(context);
    ScaffoldMessenger.of(widget.parentContext).showSnackBar(
      SnackBar(
        content: Text(
          replace
              ? 'Playing AI queue (${res.songs.length} songs)'
              : 'Added ${res.songs.length} songs to queue',
        ),
        behavior: SnackBarBehavior.floating,
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final configAsync = ref.watch(aiConfigProvider);
    final accent = Theme.of(context).colorScheme.primary;
    final media = MediaQuery.of(context);
    final bottomInset = media.viewInsets.bottom;
    final safeTop = media.padding.top;
    final safeBottom = bottomInset > 0 ? 0.0 : media.padding.bottom;

    // Reserve outer sheet vertical padding (14 + 16 = 30) plus SafeArea and a
    // small rounding buffer so ConstrainedBox + AppBottomSheetContainer never
    // overflow by 1-2px on any device density.
    final maxSheetH = (media.size.height - safeTop - bottomInset - 24)
        .clamp(220.0, media.size.height * 0.88);
    final availableContentH =
        (maxSheetH - 42.0 - safeBottom).clamp(180.0, maxSheetH);

    return AppBottomSheetContainer(
      useBlurBG: true,
      overrideUseBlur: true,
      showDragHandle: true,
      padding: EdgeInsets.fromLTRB(
        AppSpacing.s20,
        AppSpacing.s14,
        AppSpacing.s20,
        AppSpacing.s16 + bottomInset,
      ),
      child: ConstrainedBox(
        constraints: BoxConstraints(
          maxHeight: availableContentH,
        ),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
          Row(
            children: [
              Icon(LucideIcons.sparkles, color: accent, size: 22),
              const SizedBox(width: 10),
              const Expanded(
                child: Text(
                  'AI Mix (Offline Library)',
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                    color: Colors.white,
                    fontSize: 19,
                    fontWeight: FontWeight.w700,
                  ),
                ),
              ),
              const SizedBox(width: 8),
              configAsync.when(
                data: (cfg) => InkWell(
                  onTap: () async {
                    await Navigator.of(context).push(
                      riseRoute(const AiSettingsScreen()),
                    );
                    ref.invalidate(aiConfigProvider);
                  },
                  borderRadius: BorderRadius.circular(999),
                  child: Container(
                    padding: const EdgeInsets.symmetric(
                      horizontal: 10,
                      vertical: 5,
                    ),
                    decoration: BoxDecoration(
                      color: cfg.isReady
                          ? Colors.white10
                          : Colors.orange.withValues(alpha: 0.2),
                      borderRadius: BorderRadius.circular(999),
                    ),
                    child: Row(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        Icon(
                          cfg.isReady
                              ? LucideIcons.keyRound
                              : LucideIcons.settings,
                          size: 13,
                          color: cfg.isReady ? Colors.white70 : Colors.orange,
                        ),
                        const SizedBox(width: 5),
                        Text(
                          cfg.isReady ? cfg.provider.displayName : 'Setup BYOK',
                          style: TextStyle(
                            color: cfg.isReady ? Colors.white70 : Colors.orange,
                            fontSize: 11,
                            fontWeight: FontWeight.w600,
                          ),
                        ),
                      ],
                    ),
                  ),
                ),
                loading: () => const SizedBox.shrink(),
                error: (_, _) => const SizedBox.shrink(),
              ),
            ],
          ),
          const SizedBox(height: 14),
          if (_result == null)
            Flexible(child: _buildComposeView(accent))
          else
            Flexible(child: _buildPreviewView(accent)),
          ],
        ),
      ),
    );
  }

  Widget _buildComposeView(Color accent) {
    return SingleChildScrollView(
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          // Queue vs Playlist toggle
          Row(
            children: [
              Expanded(
                child: _ModeButton(
                  icon: LucideIcons.listMusic,
                  label: 'Queue',
                  selected: _target == AiOutputTarget.queue,
                  accent: accent,
                  onTap: () {
                    AppHaptics.light();
                    setState(() {
                      _target = AiOutputTarget.queue;
                      _targetManuallyChosen = true;
                    });
                  },
                ),
              ),
              const SizedBox(width: 10),
              Expanded(
                child: _ModeButton(
                  icon: LucideIcons.disc3,
                  label: 'Playlist',
                  selected: _target == AiOutputTarget.playlist,
                  accent: accent,
                  onTap: () {
                    AppHaptics.light();
                    setState(() {
                      _target = AiOutputTarget.playlist;
                      _targetManuallyChosen = true;
                    });
                  },
                ),
              ),
            ],
          ),
          const SizedBox(height: 14),

          // Prompt input
          TextField(
            controller: _promptController,
            onChanged: _onPromptChanged,
            maxLines: 3,
            minLines: 2,
            style: const TextStyle(color: Colors.white),
            decoration: InputDecoration(
              hintText:
                  'e.g. "Only phonks, high energy workout" or "Chill late night drive"',
              hintStyle: const TextStyle(color: Colors.white38, fontSize: 13),
              filled: true,
              fillColor: Colors.white.withValues(alpha: 0.06),
              border: OutlineInputBorder(
                borderRadius: BorderRadius.circular(14),
                borderSide: BorderSide.none,
              ),
            ),
          ),
          const SizedBox(height: 10),

          // Quick vibe chips
          Wrap(
            spacing: 8,
            runSpacing: 6,
            children: [
              for (final preset in _quickPrompts)
                ActionChip(
                  label: Text(
                    preset.$1,
                    style: const TextStyle(fontSize: 12, color: Colors.white),
                  ),
                  backgroundColor: Colors.white.withValues(alpha: 0.08),
                  side: BorderSide.none,
                  onPressed: () {
                    AppHaptics.light();
                    _promptController.text = preset.$2;
                  },
                ),
            ],
          ),
          const SizedBox(height: 14),

          // Optional song count parameter
          const Text(
            'Number of songs',
            style: TextStyle(
              color: Colors.white70,
              fontSize: 12,
              fontWeight: FontWeight.w600,
            ),
          ),
          const SizedBox(height: 6),
          Wrap(
            spacing: 8,
            runSpacing: 6,
            crossAxisAlignment: WrapCrossAlignment.center,
            children: [
              ChoiceChip(
                label: const Text('Auto'),
                selected: !_useCustomCount && _songCount == null,
                onSelected: (_) => setState(() {
                  _useCustomCount = false;
                  _songCount = null;
                }),
              ),
              for (final n in [10, 15, 20, 30])
                ChoiceChip(
                  label: Text('$n'),
                  selected: !_useCustomCount && _songCount == n,
                  onSelected: (_) => setState(() {
                    _useCustomCount = false;
                    _songCount = n;
                  }),
                ),
              ChoiceChip(
                label: const Text('Custom'),
                selected: _useCustomCount,
                onSelected: (_) => setState(() => _useCustomCount = true),
              ),
              if (_useCustomCount)
                SizedBox(
                  width: 72,
                  child: TextField(
                    controller: _customCountController,
                    keyboardType: TextInputType.number,
                    inputFormatters: [FilteringTextInputFormatter.digitsOnly],
                    style: const TextStyle(color: Colors.white, fontSize: 13),
                    decoration: InputDecoration(
                      hintText: '1-100',
                      hintStyle: const TextStyle(
                        color: Colors.white38,
                        fontSize: 12,
                      ),
                      isDense: true,
                      contentPadding: const EdgeInsets.symmetric(
                        horizontal: 10,
                        vertical: 8,
                      ),
                      filled: true,
                      fillColor: Colors.white10,
                      border: OutlineInputBorder(
                        borderRadius: BorderRadius.circular(10),
                        borderSide: BorderSide.none,
                      ),
                    ),
                  ),
                ),
            ],
          ),
          if (_error != null) ...[
            const SizedBox(height: 12),
            Text(
              _error!,
              style: const TextStyle(color: Colors.redAccent, fontSize: 12.5),
            ),
          ],
          const SizedBox(height: 16),

          FilledButton.icon(
            onPressed: _isBusy ? null : () => _generate(),
            style: FilledButton.styleFrom(
              backgroundColor: accent,
              foregroundColor: Colors.black,
              padding: const EdgeInsets.symmetric(vertical: 14),
              shape: RoundedRectangleBorder(
                borderRadius: BorderRadius.circular(14),
              ),
            ),
            icon: _isBusy
                ? const SizedBox(
                    width: 18,
                    height: 18,
                    child: CircularProgressIndicator(strokeWidth: 2),
                  )
                : const Icon(LucideIcons.sparkles, size: 18),
            label: Text(
              _isBusy
                  ? 'Analyzing & Curating...'
                  : _target == AiOutputTarget.queue
                  ? 'Generate Queue'
                  : 'Generate Playlist',
              style: const TextStyle(fontWeight: FontWeight.w700),
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildPreviewView(Color accent) {
    final res = _result!;
    return LayoutBuilder(
      builder: (context, constraints) {
        final tight = constraints.maxHeight < 340;
        final listMaxH = (constraints.maxHeight * 0.44).clamp(110.0, 320.0);

        return SingleChildScrollView(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              // Top bar: back to prompt + reload
              Row(
                children: [
                  TextButton.icon(
                    onPressed:
                        _isBusy ? null : () => setState(() => _result = null),
                    icon: const Icon(LucideIcons.arrowLeft, size: 16),
                    label: const Text('Edit Prompt'),
                  ),
                  const Spacer(),
                  Flexible(
                    child: Text(
                      '${res.songs.length} tracks',
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: const TextStyle(color: Colors.white60, fontSize: 12),
                    ),
                  ),
                  const SizedBox(width: 4),
                  IconButton(
                    tooltip: 'Regenerate with same parameters',
                    onPressed: _isBusy ? null : () => _generate(isReload: true),
                    icon: _isBusy
                        ? const SizedBox(
                            width: 18,
                            height: 18,
                            child: CircularProgressIndicator(strokeWidth: 2),
                          )
                        : const Icon(LucideIcons.refreshCw, color: Colors.white),
                  ),
                ],
              ),

              if (res.target == AiOutputTarget.playlist) ...[
                TextField(
                  controller: _playlistNameController,
                  style: const TextStyle(
                    color: Colors.white,
                    fontWeight: FontWeight.w600,
                  ),
                  decoration: InputDecoration(
                    labelText: 'Playlist name',
                    labelStyle: const TextStyle(color: Colors.white54),
                    isDense: true,
                    filled: true,
                    fillColor: Colors.white.withValues(alpha: 0.06),
                    border: OutlineInputBorder(
                      borderRadius: BorderRadius.circular(12),
                      borderSide: BorderSide.none,
                    ),
                  ),
                ),
                const SizedBox(height: 8),
              ],

              if (res.note != null && res.note!.isNotEmpty)
                Padding(
                  padding: const EdgeInsets.only(bottom: 8),
                  child: Text(
                    res.note!,
                    maxLines: tight ? 2 : 4,
                    overflow: TextOverflow.ellipsis,
                    style: const TextStyle(color: Colors.white60, fontSize: 12),
                  ),
                ),

              // Track preview list (bounded so keyboard/small screens never overflow)
              ConstrainedBox(
                constraints: BoxConstraints(maxHeight: listMaxH),
                child: ListView.builder(
                  shrinkWrap: true,
                  itemCount: res.songs.length,
                  itemBuilder: (context, index) {
                    final song = res.songs[index];
                    final tag = _tags[song.path];
                    final badge = tag != null
                        ? '${tag.subgenres.take(1).join()} • ${(tag.energy * 100).round()}% energy'
                        : (song.genre ?? 'Offline');
                    return ListTile(
                      dense: true,
                      contentPadding: EdgeInsets.zero,
                      leading: CircleAvatar(
                        radius: 16,
                        backgroundColor: Colors.white10,
                        child: Text(
                          '${index + 1}',
                          style: const TextStyle(
                            color: Colors.white70,
                            fontSize: 12,
                          ),
                        ),
                      ),
                      title: Text(
                        song.title,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: const TextStyle(
                          color: Colors.white,
                          fontWeight: FontWeight.w600,
                          fontSize: 13.5,
                        ),
                      ),
                      subtitle: Text(
                        '${song.artist ?? 'Unknown'} • $badge',
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: const TextStyle(
                          color: Colors.white54,
                          fontSize: 11.5,
                        ),
                      ),
                      trailing: IconButton(
                        icon: const Icon(
                          LucideIcons.x,
                          size: 16,
                          color: Colors.white54,
                        ),
                        onPressed: () {
                          setState(() {
                            final updated = List<Song>.from(res.songs)
                              ..removeAt(index);
                            _result = res.copyWith(songs: updated);
                          });
                        },
                      ),
                    );
                  },
                ),
              ),

              const SizedBox(height: 8),
              // Manual Add + AI Refine row
              Row(
                children: [
                  OutlinedButton.icon(
                    onPressed: _isBusy ? null : _pickManualSong,
                    style: OutlinedButton.styleFrom(
                      padding: const EdgeInsets.symmetric(
                        horizontal: 12,
                        vertical: 10,
                      ),
                    ),
                    icon: const Icon(LucideIcons.plus, size: 15),
                    label: const Text(
                      'Add Song',
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                    ),
                  ),
                  const SizedBox(width: 8),
                  Expanded(
                    child: TextField(
                      controller: _refineController,
                      style: const TextStyle(color: Colors.white, fontSize: 13),
                      onSubmitted: (_) => _refine(),
                      decoration: InputDecoration(
                        hintText: 'Refine (e.g. "more chill")',
                        hintStyle: const TextStyle(
                          color: Colors.white38,
                          fontSize: 12,
                        ),
                        isDense: true,
                        contentPadding: const EdgeInsets.symmetric(
                          horizontal: 12,
                          vertical: 10,
                        ),
                        filled: true,
                        fillColor: Colors.white10,
                        border: OutlineInputBorder(
                          borderRadius: BorderRadius.circular(12),
                          borderSide: BorderSide.none,
                        ),
                        suffixIcon: IconButton(
                          icon: Icon(LucideIcons.send, size: 16, color: accent),
                          onPressed: _isBusy ? null : _refine,
                        ),
                      ),
                    ),
                  ),
                ],
              ),

              if (_error != null) ...[
                const SizedBox(height: 8),
                Text(
                  _error!,
                  style: const TextStyle(color: Colors.redAccent, fontSize: 12),
                ),
              ],

              const SizedBox(height: 12),
              if (res.target == AiOutputTarget.playlist)
                FilledButton.icon(
                  onPressed: res.songs.isEmpty ? null : _applyPlaylist,
                  style: FilledButton.styleFrom(
                    backgroundColor: accent,
                    foregroundColor: Colors.black,
                    padding: const EdgeInsets.symmetric(vertical: 13),
                  ),
                  icon: const Icon(LucideIcons.check, size: 18),
                  label: const Text(
                    'Save Playlist',
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(fontWeight: FontWeight.w700),
                  ),
                )
              else
                Row(
                  children: [
                    Expanded(
                      child: OutlinedButton.icon(
                        onPressed: res.songs.isEmpty
                            ? null
                            : () => _applyQueue(replace: false),
                        icon: const Icon(LucideIcons.listPlus, size: 17),
                        label: const FittedBox(
                          fit: BoxFit.scaleDown,
                          child: Text('Add to Queue', maxLines: 1),
                        ),
                      ),
                    ),
                    const SizedBox(width: 10),
                    Expanded(
                      child: FilledButton.icon(
                        onPressed: res.songs.isEmpty
                            ? null
                            : () => _applyQueue(replace: true),
                        style: FilledButton.styleFrom(
                          backgroundColor: accent,
                          foregroundColor: Colors.black,
                          padding: const EdgeInsets.symmetric(vertical: 13),
                        ),
                        icon: const Icon(LucideIcons.play, size: 17),
                        label: const FittedBox(
                          fit: BoxFit.scaleDown,
                          child: Text(
                            'Play Queue',
                            maxLines: 1,
                            style: TextStyle(fontWeight: FontWeight.w700),
                          ),
                        ),
                      ),
                    ),
                  ],
                ),
            ],
          ),
        );
      },
    );
  }
}

class _ModeButton extends StatelessWidget {
  const _ModeButton({
    required this.icon,
    required this.label,
    required this.selected,
    required this.accent,
    required this.onTap,
  });

  final IconData icon;
  final String label;
  final bool selected;
  final Color accent;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    return InkWell(
      onTap: onTap,
      borderRadius: BorderRadius.circular(14),
      child: Container(
        padding: const EdgeInsets.symmetric(vertical: 11),
        decoration: BoxDecoration(
          color: selected
              ? accent.withValues(alpha: 0.18)
              : Colors.white.withValues(alpha: 0.06),
          borderRadius: BorderRadius.circular(14),
          border: Border.all(
            color: selected ? accent : Colors.white12,
            width: 1.2,
          ),
        ),
        child: Row(
          mainAxisAlignment: MainAxisAlignment.center,
          children: [
            Icon(icon, size: 17, color: selected ? accent : Colors.white70),
            const SizedBox(width: 8),
            Flexible(
              child: Text(
                label,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(
                  color: selected ? accent : Colors.white70,
                  fontWeight: FontWeight.w700,
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }
}

class _ManualSongPickerSheet extends StatefulWidget {
  const _ManualSongPickerSheet({required this.songs});

  final List<Song> songs;

  @override
  State<_ManualSongPickerSheet> createState() => _ManualSongPickerSheetState();
}

class _ManualSongPickerSheetState extends State<_ManualSongPickerSheet> {
  String _query = '';

  @override
  Widget build(BuildContext context) {
    final filtered = _query.trim().isEmpty
        ? widget.songs
        : widget.songs.where((s) {
            final q = _query.toLowerCase();
            return s.title.toLowerCase().contains(q) ||
                (s.artist ?? '').toLowerCase().contains(q);
          }).toList();

    return SafeArea(
      child: SizedBox(
        height: MediaQuery.sizeOf(context).height * 0.65,
        child: Padding(
          padding: const EdgeInsets.all(16),
          child: Column(
            children: [
              TextField(
                autofocus: true,
                style: const TextStyle(color: Colors.white),
                onChanged: (v) => setState(() => _query = v),
                decoration: InputDecoration(
                  hintText: 'Search offline songs...',
                  hintStyle: const TextStyle(color: Colors.white38),
                  prefixIcon: const Icon(
                    LucideIcons.search,
                    color: Colors.white54,
                  ),
                  filled: true,
                  fillColor: Colors.white10,
                  border: OutlineInputBorder(
                    borderRadius: BorderRadius.circular(12),
                    borderSide: BorderSide.none,
                  ),
                ),
              ),
              const SizedBox(height: 10),
              Expanded(
                child: ListView.builder(
                  itemCount: filtered.length,
                  itemBuilder: (_, i) {
                    final song = filtered[i];
                    return ListTile(
                      title: Text(
                        song.title,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: const TextStyle(color: Colors.white),
                      ),
                      subtitle: Text(
                        song.artist ?? 'Unknown Artist',
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: const TextStyle(color: Colors.white54),
                      ),
                      onTap: () => Navigator.pop(context, song),
                    );
                  },
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}
