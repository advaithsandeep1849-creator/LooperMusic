import 'dart:io';
import 'dart:ui' as ui;

import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:looper_player/core/services/haptics/app_haptics.dart';
import 'package:looper_player/features/ai/data/ai_client.dart';
import 'package:looper_player/features/ai/data/ai_settings_store.dart';
import 'package:looper_player/features/analyze/data/rewind_capsule_service.dart';
import 'package:looper_player/features/analyze/domain/rewind_capsule_models.dart';
import 'package:looper_player/features/analyze/presentation/providers/analyze_notifier.dart';
import 'package:looper_player/features/library/presentation/providers/library/library_notifier.dart';
import 'package:looper_player/features/playback/presentation/providers/playback/playback_notifier.dart';
import 'package:looper_player/ui/widgets/sheets/app_bottom_sheet.dart';
import 'package:lucide_icons_flutter/lucide_icons.dart';
import 'package:path_provider/path_provider.dart';
import 'package:share_plus/share_plus.dart';

Future<void> showRewindCapsuleSheet(
  BuildContext context, {
  RewindPeriod? initialPeriod,
}) {
  return showModalBottomSheet<void>(
    context: context,
    useRootNavigator: true,
    isScrollControlled: true,
    backgroundColor: Colors.transparent,
    builder: (_) => RewindCapsuleSheet(initialPeriod: initialPeriod),
  );
}

class RewindCapsuleSheet extends ConsumerStatefulWidget {
  const RewindCapsuleSheet({super.key, this.initialPeriod});

  final RewindPeriod? initialPeriod;

  @override
  ConsumerState<RewindCapsuleSheet> createState() => _RewindCapsuleSheetState();
}

class _RewindCapsuleSheetState extends ConsumerState<RewindCapsuleSheet> {
  final _pageController = PageController();
  final _shareCardKey = GlobalKey();
  final _service = RewindCapsuleService();

  late List<RewindPeriod> _periods;
  late RewindPeriod _selectedPeriod;
  RewindCapsuleData? _data;
  bool _loading = true;
  bool _savingCleanup = false;
  bool _sharing = false;
  int _pageIndex = 0;

  @override
  void initState() {
    super.initState();
    final events = ref.read(playEventsProvider).value ?? const [];
    _periods = RewindCapsuleService.availablePeriods(events);
    _selectedPeriod = widget.initialPeriod ?? _periods.first;
    _loadCapsule();
  }

  @override
  void dispose() {
    _pageController.dispose();
    super.dispose();
  }

  Future<void> _loadCapsule() async {
    setState(() {
      _loading = true;
      _pageIndex = 0;
    });
    if (_pageController.hasClients) {
      _pageController.jumpToPage(0);
    }

    final events = ref.read(playEventsProvider).value ?? const [];
    final songs = ref.read(libraryProvider).songs;

    AiClient? aiClient;
    try {
      final cfg = await AiSettingsStore.instance.loadActiveConfig();
      if (cfg.isReady) {
        final key = await AiSettingsStore.instance.getApiKey(cfg.provider);
        aiClient = AiClientFactory.create(config: cfg, apiKey: key);
      }
    } catch (_) {}

    final data = await _service.buildCapsule(
      period: _selectedPeriod,
      events: events,
      songs: songs,
      aiClient: aiClient,
    );

    if (!mounted) return;
    setState(() {
      _data = data;
      _loading = false;
    });
  }

  Future<void> _saveCleanupToLibrary() async {
    final data = _data;
    if (data == null || data.cleanedSuggestions.isEmpty || _savingCleanup) {
      return;
    }
    setState(() => _savingCleanup = true);
    final pending =
        data.cleanedSuggestions.where((s) => !s.savedToLibrary).toList();
    final updated = await _service.saveCleanedMetadataToLibrary(pending);
    if (!mounted) return;
    setState(() {
      _savingCleanup = false;
      _data = data.copyWith(
        cleanedSuggestions: [
          for (final item in data.cleanedSuggestions)
            item.copyWith(savedToLibrary: true),
        ],
      );
    });
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(
        content: Text('Saved $updated cleaned track(s) to your library.'),
        behavior: SnackBarBehavior.floating,
      ),
    );
  }

  Future<void> _shareSummaryCard() async {
    if (_sharing) return;
    setState(() => _sharing = true);
    try {
      final boundary = _shareCardKey.currentContext?.findRenderObject()
          as RenderRepaintBoundary?;
      if (boundary == null) return;
      final image = await boundary.toImage(pixelRatio: 2.5);
      final byteData = await image.toByteData(format: ui.ImageByteFormat.png);
      if (byteData == null) return;
      final dir = await getTemporaryDirectory();
      final file = File(
        '${dir.path}${Platform.pathSeparator}rewind_capsule_${_selectedPeriod.year}_${_selectedPeriod.month ?? 'year'}.png',
      );
      await file.writeAsBytes(byteData.buffer.asUint8List());
      await SharePlus.instance.share(
        ShareParams(
          files: [XFile(file.path)],
          text: 'My ${_selectedPeriod.label} Rewind Capsule on Looper',
        ),
      );
    } finally {
      if (mounted) setState(() => _sharing = false);
    }
  }

  List<Widget> _buildSlides(RewindCapsuleData data, Color accent) {
    final slides = <Widget>[
      _TimeAndGlobalSlide(data: data, accent: accent),
      _TopArtistSlide(data: data, accent: accent),
      _TopSongsSlide(data: data, accent: accent),
      _VibeAndPersonaSlide(data: data, accent: accent),
      if (data.cleanedSuggestions.isNotEmpty)
        _CleanupSlide(
          suggestions: data.cleanedSuggestions,
          accent: accent,
          saving: _savingCleanup,
          onSave: _saveCleanupToLibrary,
        ),
      _SummaryCardSlide(
        data: data,
        accent: accent,
        shareKey: _shareCardKey,
        sharing: _sharing,
        onShare: _shareSummaryCard,
        onPlayTop: () {
          AppHaptics.medium();
          ref
              .read(playbackProvider.notifier)
              .setPlaylist(data.topSongs.map((s) => s.song).toList());
          Navigator.pop(context);
        },
      ),
    ];
    return slides;
  }

  @override
  Widget build(BuildContext context) {
    final accent = Theme.of(context).colorScheme.primary;
    final height = MediaQuery.sizeOf(context).height * 0.78;
    final slides = (_data != null && _data!.hasData)
        ? _buildSlides(_data!, accent)
        : const <Widget>[];

    return AppBottomSheetContainer(
      useBlurBG: true,
      showDragHandle: false,
      height: height,
      padding: EdgeInsets.zero,
      child: Container(
        decoration: BoxDecoration(
          gradient: LinearGradient(
            begin: Alignment.topLeft,
            end: Alignment.bottomRight,
            colors: [
              accent.withValues(alpha: 0.16),
              Colors.transparent,
            ],
          ),
        ),
        child: Column(
        children: [
          const SizedBox(height: 10),
          Container(
            width: 38,
            height: 4,
            decoration: BoxDecoration(
              color: Colors.white24,
              borderRadius: BorderRadius.circular(2),
            ),
          ),
          // Story progress bars
          if (slides.isNotEmpty)
            Padding(
              padding: const EdgeInsets.fromLTRB(16, 12, 16, 4),
              child: Row(
                children: [
                  for (var i = 0; i < slides.length; i++)
                    Expanded(
                      child: Container(
                        height: 3,
                        margin: EdgeInsets.only(
                          right: i == slides.length - 1 ? 0 : 4,
                        ),
                        decoration: BoxDecoration(
                          color: i <= _pageIndex ? accent : Colors.white24,
                          borderRadius: BorderRadius.circular(2),
                        ),
                      ),
                    ),
                ],
              ),
            ),

          // Header: Rewind Capsule + Period Selector
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 8, 12, 6),
            child: Row(
              children: [
                Icon(LucideIcons.disc3, color: accent, size: 18),
                const SizedBox(width: 8),
                const Text(
                  'Rewind Capsule',
                  style: TextStyle(
                    color: Colors.white,
                    fontSize: 16,
                    fontWeight: FontWeight.w700,
                  ),
                ),
                const Spacer(),
                Container(
                  padding: const EdgeInsets.symmetric(horizontal: 10),
                  decoration: BoxDecoration(
                    color: Colors.white10,
                    borderRadius: BorderRadius.circular(999),
                  ),
                  child: DropdownButtonHideUnderline(
                    child: DropdownButton<RewindPeriod>(
                      value: _selectedPeriod,
                      dropdownColor: const Color(0xFF1B1B22),
                      iconEnabledColor: Colors.white70,
                      style: const TextStyle(
                        color: Colors.white,
                        fontSize: 12.5,
                        fontWeight: FontWeight.w600,
                      ),
                      items: [
                        for (final p in _periods)
                          DropdownMenuItem(value: p, child: Text(p.label)),
                      ],
                      onChanged: (p) {
                        if (p == null || p == _selectedPeriod) return;
                        setState(() => _selectedPeriod = p);
                        _loadCapsule();
                      },
                    ),
                  ),
                ),
                IconButton(
                  icon: const Icon(LucideIcons.x, color: Colors.white60, size: 18),
                  onPressed: () => Navigator.pop(context),
                ),
              ],
            ),
          ),

          // Story Deck Body
          Expanded(
            child: _loading
                ? const Center(
                    child: Column(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        CircularProgressIndicator(),
                        SizedBox(height: 12),
                        Text(
                          'Packing your Rewind Capsule...',
                          style: TextStyle(color: Colors.white70, fontSize: 13),
                        ),
                      ],
                    ),
                  )
                : (_data == null || !_data!.hasData)
                ? const Center(
                    child: Padding(
                      padding: EdgeInsets.all(24),
                      child: Text(
                        'No listening history recorded for this period yet.',
                        textAlign: TextAlign.center,
                        style: TextStyle(color: Colors.white60, fontSize: 14),
                      ),
                    ),
                  )
                : GestureDetector(
                    behavior: HitTestBehavior.translucent,
                    onTapUp: (details) {
                      final width = MediaQuery.sizeOf(context).width;
                      if (details.localPosition.dx < width * 0.25 &&
                          _pageIndex > 0) {
                        _pageController.previousPage(
                          duration: const Duration(milliseconds: 240),
                          curve: Curves.easeOut,
                        );
                      } else if (details.localPosition.dx > width * 0.75 &&
                          _pageIndex < slides.length - 1) {
                        _pageController.nextPage(
                          duration: const Duration(milliseconds: 240),
                          curve: Curves.easeOut,
                        );
                      }
                    },
                    child: PageView(
                      controller: _pageController,
                      onPageChanged: (i) => setState(() => _pageIndex = i),
                      children: slides,
                    ),
                  ),
          ),
          if (slides.isNotEmpty)
            Padding(
              padding: const EdgeInsets.only(bottom: 12),
              child: Text(
                'Swipe or tap edges • ${_pageIndex + 1} / ${slides.length}',
                style: const TextStyle(color: Colors.white38, fontSize: 11),
              ),
            ),
          ],
        ),
      ),
    );
  }
}

class _TimeAndGlobalSlide extends StatelessWidget {
  const _TimeAndGlobalSlide({required this.data, required this.accent});

  final RewindCapsuleData data;
  final Color accent;

  @override
  Widget build(BuildContext context) {
    final hours = data.totalListeningTime.inMinutes / 60.0;
    final mins = data.totalListeningTime.inMinutes;
    final b = data.globalBenchmark;

    return Padding(
      padding: const EdgeInsets.all(24),
      child: Column(
        mainAxisAlignment: MainAxisAlignment.center,
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(
            data.period.label.toUpperCase(),
            style: TextStyle(
              color: accent,
              letterSpacing: 1.4,
              fontSize: 12,
              fontWeight: FontWeight.w700,
            ),
          ),
          const SizedBox(height: 12),
          Text(
            hours >= 1
                ? '${hours.toStringAsFixed(1)} hours'
                : '$mins minutes',
            style: const TextStyle(
              color: Colors.white,
              fontSize: 42,
              fontWeight: FontWeight.w800,
              height: 1.05,
            ),
          ),
          const SizedBox(height: 6),
          Text(
            'across ${data.totalPlays} plays and ${data.uniqueSongs} unique songs',
            style: const TextStyle(color: Colors.white70, fontSize: 15),
          ),
          const SizedBox(height: 28),
          Container(
            padding: const EdgeInsets.all(18),
            decoration: BoxDecoration(
              color: Colors.white.withValues(alpha: 0.08),
              borderRadius: BorderRadius.circular(18),
              border: Border.all(color: accent.withValues(alpha: 0.35)),
            ),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Row(
                  children: [
                    Icon(LucideIcons.globe, color: accent, size: 18),
                    const SizedBox(width: 8),
                    Text(
                      '${b.percentileHeadline} Listener Globally',
                      style: const TextStyle(
                        color: Colors.white,
                        fontSize: 17,
                        fontWeight: FontWeight.w700,
                      ),
                    ),
                  ],
                ),
                const SizedBox(height: 8),
                Text(
                  'Your ${hours.toStringAsFixed(1)}h vs. ~${b.globalAverageHours.round()}h global average for this period.',
                  style: const TextStyle(color: Colors.white70, fontSize: 13),
                ),
                const SizedBox(height: 6),
                Text(
                  b.benchmarkSourceNote,
                  style: const TextStyle(color: Colors.white38, fontSize: 11),
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }
}

class _TopArtistSlide extends StatelessWidget {
  const _TopArtistSlide({required this.data, required this.accent});

  final RewindCapsuleData data;
  final Color accent;

  @override
  Widget build(BuildContext context) {
    final top = data.topArtists.isNotEmpty ? data.topArtists.first : null;
    final artistPct = data.globalBenchmark.topArtistEstimatedPercent;

    return Padding(
      padding: const EdgeInsets.all(24),
      child: Column(
        mainAxisAlignment: MainAxisAlignment.center,
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(
            'YOUR #1 ARTIST',
            style: TextStyle(
              color: accent,
              letterSpacing: 1.4,
              fontSize: 12,
              fontWeight: FontWeight.w700,
            ),
          ),
          const SizedBox(height: 12),
          Text(
            top?.artist ?? 'Your Library',
            maxLines: 2,
            overflow: TextOverflow.ellipsis,
            style: const TextStyle(
              color: Colors.white,
              fontSize: 34,
              fontWeight: FontWeight.w800,
            ),
          ),
          if (top != null) ...[
            const SizedBox(height: 8),
            Text(
              '${top.listened.inMinutes} mins • ${top.playCount} plays'
              '${artistPct != null ? ' • Est. Top ${artistPct < 1 ? artistPct.toStringAsFixed(1) : artistPct.round()}% fan' : ''}',
              style: const TextStyle(color: Colors.white70, fontSize: 14),
            ),
          ],
          const SizedBox(height: 22),
          for (var i = 1; i < data.topArtists.length; i++)
            Padding(
              padding: const EdgeInsets.only(bottom: 10),
              child: Row(
                children: [
                  Text(
                    '#${i + 1}',
                    style: TextStyle(
                      color: accent,
                      fontWeight: FontWeight.w700,
                      fontSize: 14,
                    ),
                  ),
                  const SizedBox(width: 12),
                  Expanded(
                    child: Text(
                      data.topArtists[i].artist,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: const TextStyle(
                        color: Colors.white,
                        fontSize: 15,
                        fontWeight: FontWeight.w600,
                      ),
                    ),
                  ),
                  Text(
                    '${data.topArtists[i].listened.inMinutes}m',
                    style: const TextStyle(color: Colors.white54, fontSize: 13),
                  ),
                ],
              ),
            ),
        ],
      ),
    );
  }
}

class _TopSongsSlide extends StatelessWidget {
  const _TopSongsSlide({required this.data, required this.accent});

  final RewindCapsuleData data;
  final Color accent;

  @override
  Widget build(BuildContext context) {
    final top5 = data.topSongs.take(5).toList();
    return Padding(
      padding: const EdgeInsets.all(24),
      child: Column(
        mainAxisAlignment: MainAxisAlignment.center,
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(
            'ON REPEAT',
            style: TextStyle(
              color: accent,
              letterSpacing: 1.4,
              fontSize: 12,
              fontWeight: FontWeight.w700,
            ),
          ),
          const SizedBox(height: 10),
          const Text(
            'Your Top Tracks',
            style: TextStyle(
              color: Colors.white,
              fontSize: 28,
              fontWeight: FontWeight.w800,
            ),
          ),
          const SizedBox(height: 18),
          for (var i = 0; i < top5.length; i++)
            Padding(
              padding: const EdgeInsets.only(bottom: 12),
              child: Row(
                children: [
                  CircleAvatar(
                    radius: 15,
                    backgroundColor: i == 0 ? accent : Colors.white12,
                    child: Text(
                      '${i + 1}',
                      style: TextStyle(
                        color: i == 0 ? Colors.black : Colors.white,
                        fontWeight: FontWeight.w700,
                        fontSize: 12,
                      ),
                    ),
                  ),
                  const SizedBox(width: 12),
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(
                          top5[i].displayTitle,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: const TextStyle(
                            color: Colors.white,
                            fontWeight: FontWeight.w700,
                            fontSize: 14.5,
                          ),
                        ),
                        Text(
                          '${top5[i].displayArtist} • ${top5[i].playCount} plays',
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: const TextStyle(
                            color: Colors.white54,
                            fontSize: 12,
                          ),
                        ),
                      ],
                    ),
                  ),
                ],
              ),
            ),
        ],
      ),
    );
  }
}

class _VibeAndPersonaSlide extends StatelessWidget {
  const _VibeAndPersonaSlide({required this.data, required this.accent});

  final RewindCapsuleData data;
  final Color accent;

  @override
  Widget build(BuildContext context) {
    final title = data.aiPersonalityTitle ?? '${data.peakDayPart} Listener';
    final blurb = data.aiPersonalityBlurb ??
        'You hit your groove during the ${data.peakDayPart.toLowerCase()}, building a ${data.longestStreakDays}-day streak across ${data.uniqueArtists} artists.';

    return Padding(
      padding: const EdgeInsets.all(24),
      child: Column(
        mainAxisAlignment: MainAxisAlignment.center,
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(
            data.usedAi ? 'AI LISTENING PERSONA' : 'YOUR LISTENING VIBE',
            style: TextStyle(
              color: accent,
              letterSpacing: 1.4,
              fontSize: 12,
              fontWeight: FontWeight.w700,
            ),
          ),
          const SizedBox(height: 10),
          Text(
            title,
            style: const TextStyle(
              color: Colors.white,
              fontSize: 30,
              fontWeight: FontWeight.w800,
            ),
          ),
          const SizedBox(height: 12),
          Text(
            blurb,
            style: const TextStyle(
              color: Colors.white70,
              fontSize: 14.5,
              height: 1.45,
            ),
          ),
          const SizedBox(height: 20),
          if (data.topGenres.isNotEmpty)
            Wrap(
              spacing: 8,
              runSpacing: 8,
              children: [
                for (final g in data.topGenres)
                  Chip(
                    label: Text(
                      g.genre,
                      style: const TextStyle(color: Colors.white, fontSize: 12),
                    ),
                    backgroundColor: Colors.white12,
                    side: BorderSide.none,
                  ),
              ],
            ),
          const SizedBox(height: 12),
          Text(
            'Longest streak: ${data.longestStreakDays} day(s) • Peak time: ${data.peakDayPart}',
            style: const TextStyle(color: Colors.white54, fontSize: 12.5),
          ),
        ],
      ),
    );
  }
}

class _CleanupSlide extends StatelessWidget {
  const _CleanupSlide({
    required this.suggestions,
    required this.accent,
    required this.saving,
    required this.onSave,
  });

  final List<CleanedTrackSuggestion> suggestions;
  final Color accent;
  final bool saving;
  final VoidCallback onSave;

  @override
  Widget build(BuildContext context) {
    final allSaved = suggestions.every((s) => s.savedToLibrary);
    return Padding(
      padding: const EdgeInsets.fromLTRB(20, 12, 20, 12),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Text(
            'BYOK METADATA CLEANUP',
            style: TextStyle(
              color: accent,
              letterSpacing: 1.3,
              fontSize: 11.5,
              fontWeight: FontWeight.w700,
            ),
          ),
          const SizedBox(height: 6),
          Text(
            'Identified ${suggestions.length} messy offline track(s)',
            style: const TextStyle(
              color: Colors.white,
              fontSize: 20,
              fontWeight: FontWeight.w800,
            ),
          ),
          const SizedBox(height: 6),
          const Text(
            'Saving these cleaned titles & artists to your library saves AI power/tokens in future recaps and AI mixes.',
            style: TextStyle(color: Colors.white70, fontSize: 12.5),
          ),
          const SizedBox(height: 12),
          Expanded(
            child: ListView.builder(
              itemCount: suggestions.length,
              itemBuilder: (_, i) {
                final item = suggestions[i];
                return ListTile(
                  dense: true,
                  contentPadding: EdgeInsets.zero,
                  title: Text(
                    '${item.cleanedTitle} — ${item.cleanedArtist}',
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: const TextStyle(
                      color: Colors.white,
                      fontWeight: FontWeight.w600,
                      fontSize: 13.5,
                    ),
                  ),
                  subtitle: Text(
                    'Was: ${item.originalTitle} (${item.originalArtist ?? 'Unknown'})',
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: const TextStyle(color: Colors.white38, fontSize: 11.5),
                  ),
                  trailing: Icon(
                    item.savedToLibrary
                        ? LucideIcons.check
                        : LucideIcons.sparkles,
                    color: item.savedToLibrary ? Colors.greenAccent : accent,
                    size: 16,
                  ),
                );
              },
            ),
          ),
          const SizedBox(height: 8),
          FilledButton.icon(
            onPressed: (allSaved || saving) ? null : onSave,
            style: FilledButton.styleFrom(
              backgroundColor: accent,
              foregroundColor: Colors.black,
            ),
            icon: Icon(
              allSaved ? LucideIcons.check : LucideIcons.save,
              size: 17,
            ),
            label: Text(
              allSaved
                  ? 'Saved to Library'
                  : saving
                  ? 'Saving...'
                  : 'Save Cleaned Tags to Library',
              style: const TextStyle(fontWeight: FontWeight.w700),
            ),
          ),
        ],
      ),
    );
  }
}

class _SummaryCardSlide extends StatelessWidget {
  const _SummaryCardSlide({
    required this.data,
    required this.accent,
    required this.shareKey,
    required this.sharing,
    required this.onShare,
    required this.onPlayTop,
  });

  final RewindCapsuleData data;
  final Color accent;
  final GlobalKey shareKey;
  final bool sharing;
  final VoidCallback onShare;
  final VoidCallback onPlayTop;

  @override
  Widget build(BuildContext context) {
    final hours = (data.totalListeningTime.inMinutes / 60.0).toStringAsFixed(1);
    return Padding(
      padding: const EdgeInsets.fromLTRB(20, 8, 20, 12),
      child: Column(
        children: [
          Expanded(
            child: RepaintBoundary(
              key: shareKey,
              child: Container(
                width: double.infinity,
                padding: const EdgeInsets.all(20),
                decoration: BoxDecoration(
                  gradient: LinearGradient(
                    begin: Alignment.topLeft,
                    end: Alignment.bottomRight,
                    colors: [
                      accent.withValues(alpha: 0.35),
                      const Color(0xFF181524),
                      const Color(0xFF0E0E13),
                    ],
                  ),
                  borderRadius: BorderRadius.circular(22),
                  border: Border.all(color: Colors.white12),
                ),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Row(
                      children: [
                        Icon(LucideIcons.disc3, color: accent, size: 18),
                        const SizedBox(width: 8),
                        Text(
                          'LOOPER • ${data.period.label.toUpperCase()}',
                          style: const TextStyle(
                            color: Colors.white70,
                            fontSize: 11,
                            fontWeight: FontWeight.w700,
                            letterSpacing: 1.2,
                          ),
                        ),
                      ],
                    ),
                    const SizedBox(height: 12),
                    Text(
                      '$hours hrs • ${data.globalBenchmark.percentileHeadline} Globally',
                      style: const TextStyle(
                        color: Colors.white,
                        fontSize: 20,
                        fontWeight: FontWeight.w800,
                      ),
                    ),
                    const SizedBox(height: 14),
                    if (data.topArtists.isNotEmpty) ...[
                      Text(
                        'TOP ARTIST: ${data.topArtists.first.artist}',
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(
                          color: accent,
                          fontSize: 12.5,
                          fontWeight: FontWeight.w700,
                        ),
                      ),
                      const SizedBox(height: 10),
                    ],
                    for (var i = 0; i < data.topSongs.take(5).length; i++)
                      Padding(
                        padding: const EdgeInsets.only(bottom: 5),
                        child: Text(
                          '${i + 1}. ${data.topSongs[i].displayTitle} — ${data.topSongs[i].displayArtist}',
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: const TextStyle(
                            color: Colors.white,
                            fontSize: 12.5,
                          ),
                        ),
                      ),
                    const Spacer(),
                    if (data.aiPersonalityTitle != null)
                      Text(
                        data.aiPersonalityTitle!,
                        style: const TextStyle(
                          color: Colors.white70,
                          fontSize: 12,
                          fontStyle: FontStyle.italic,
                        ),
                      ),
                  ],
                ),
              ),
            ),
          ),
          const SizedBox(height: 12),
          Row(
            children: [
              Expanded(
                child: OutlinedButton.icon(
                  onPressed: sharing ? null : onShare,
                  icon: const Icon(LucideIcons.share2, size: 16),
                  label: Text(sharing ? 'Sharing...' : 'Share Capsule'),
                ),
              ),
              const SizedBox(width: 10),
              Expanded(
                child: FilledButton.icon(
                  onPressed: onPlayTop,
                  style: FilledButton.styleFrom(
                    backgroundColor: accent,
                    foregroundColor: Colors.black,
                  ),
                  icon: const Icon(LucideIcons.play, size: 16),
                  label: const Text(
                    'Play Top Mix',
                    style: TextStyle(fontWeight: FontWeight.w700),
                  ),
                ),
              ),
            ],
          ),
        ],
      ),
    );
  }
}
