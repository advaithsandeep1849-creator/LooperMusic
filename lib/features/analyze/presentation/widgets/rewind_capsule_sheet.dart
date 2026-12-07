import 'dart:io';
import 'dart:math' as math;
import 'dart:ui' as ui;

import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:looper_player/core/services/haptics/app_haptics.dart';
import 'package:looper_player/core/theme/app_tokens.dart';
import 'package:looper_player/features/achievements/domain/achievement_models.dart';
import 'package:looper_player/features/achievements/presentation/achievements_notifier.dart';
import 'package:looper_player/features/ai/data/ai_client.dart';
import 'package:looper_player/features/ai/data/ai_settings_store.dart';
import 'package:looper_player/features/analyze/data/rewind_capsule_service.dart';
import 'package:looper_player/features/analyze/domain/rewind_capsule_models.dart';
import 'package:looper_player/features/analyze/presentation/providers/analyze_notifier.dart';
import 'package:looper_player/features/library/presentation/providers/library/library_notifier.dart';
import 'package:looper_player/features/playback/presentation/providers/playback/playback_notifier.dart';
import 'package:looper_player/ui/widgets/common/optimized_image.dart';
import 'package:looper_player/ui/widgets/common/song_artwork.dart';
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

class _RewindCapsuleSheetState extends ConsumerState<RewindCapsuleSheet>
    with SingleTickerProviderStateMixin {
  final _pageController = PageController();
  final _shareCardKey = GlobalKey();
  final _service = RewindCapsuleService();
  late final AnimationController _ambientController;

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
    _ambientController = AnimationController(
      vsync: this,
      duration: const Duration(seconds: 18),
    )..repeat();
    final events = ref.read(playEventsProvider).value ?? const [];
    _periods = RewindCapsuleService.availablePeriods(events);
    _selectedPeriod = widget.initialPeriod ?? _periods.first;
    _loadCapsule();
    Future.microtask(() {
      if (mounted) {
        ref
            .read(achievementsProvider.notifier)
            .onFeatureEarned(AchievementId.timeTraveler);
      }
    });
  }

  @override
  void dispose() {
    _ambientController.dispose();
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
    final reduceMotion = MediaQuery.disableAnimationsOf(context);
    if (reduceMotion && _ambientController.isAnimating) {
      _ambientController.stop();
    } else if (!reduceMotion && !_ambientController.isAnimating) {
      _ambientController.repeat();
    }
    final height = MediaQuery.sizeOf(context).height * 0.80;
    final slides = (_data != null && _data!.hasData)
        ? _buildSlides(_data!, accent)
        : const <Widget>[];

    return AppBottomSheetContainer(
      useBlurBG: true,
      showDragHandle: true,
      height: height,
      padding: EdgeInsets.zero,
      child: Stack(
        children: [
          Positioned.fill(
            child: RepaintBoundary(
              child: _CapsuleAuroraBackdrop(
                animation: _ambientController,
                accent: accent,
                pageIndex: _pageIndex,
                reduceMotion: reduceMotion,
              ),
            ),
          ),
          Column(
        children: [
          // Story progress bars (pill segments)
          if (slides.isNotEmpty)
            Padding(
              padding: const EdgeInsets.fromLTRB(
                AppSpacing.s20,
                0,
                AppSpacing.s20,
                AppSpacing.s4,
              ),
              child: Row(
                children: [
                  for (var i = 0; i < slides.length; i++)
                    Expanded(
                      child: AnimatedContainer(
                        duration: AppDurations.medium1,
                        height: 3.5,
                        margin: EdgeInsets.only(
                          right: i == slides.length - 1 ? 0 : 5,
                        ),
                        decoration: BoxDecoration(
                          color: i <= _pageIndex ? accent : Colors.white24,
                          borderRadius: BorderRadius.circular(AppRadius.pill),
                        ),
                      ),
                    ),
                ],
              ),
            ),

          // Header: Rewind Capsule + Pill Period Selector
          Padding(
            padding: const EdgeInsets.fromLTRB(
              AppSpacing.s20,
              AppSpacing.s10,
              AppSpacing.s16,
              AppSpacing.s8,
            ),
            child: Row(
              children: [
                Container(
                  width: 32,
                  height: 32,
                  decoration: BoxDecoration(
                    shape: BoxShape.circle,
                    color: accent.withValues(alpha: 0.16),
                    border: Border.all(color: accent.withValues(alpha: 0.35)),
                  ),
                  child: Icon(LucideIcons.disc3, color: accent, size: 17),
                ),
                const SizedBox(width: 10),
                const Expanded(
                  child: Text(
                    'Rewind Capsule',
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(
                      color: Colors.white,
                      fontSize: 16,
                      fontWeight: FontWeight.w800,
                      letterSpacing: -0.2,
                    ),
                  ),
                ),
                Container(
                  height: 34,
                  padding: const EdgeInsets.symmetric(horizontal: 12),
                  decoration: BoxDecoration(
                    color: Colors.white.withValues(alpha: 0.08),
                    borderRadius: BorderRadius.circular(999),
                    border: Border.all(color: Colors.white12),
                  ),
                  child: DropdownButtonHideUnderline(
                    child: DropdownButton<RewindPeriod>(
                      value: _selectedPeriod,
                      isDense: true,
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
                const SizedBox(width: 8),
                InkWell(
                  onTap: () => Navigator.pop(context),
                  borderRadius: BorderRadius.circular(999),
                  child: Container(
                    width: 34,
                    height: 34,
                    decoration: BoxDecoration(
                      shape: BoxShape.circle,
                      color: Colors.white.withValues(alpha: 0.08),
                      border: Border.all(color: Colors.white12),
                    ),
                    child: const Icon(
                      LucideIcons.x,
                      color: Colors.white70,
                      size: 16,
                    ),
                  ),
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
      ],
      ),
    );
  }
}

const _kCapsuleRose = Color(0xFFFF5E9C);
const _kCapsuleViolet = Color(0xFF7C5CFF);
const _kCapsuleTeal = Color(0xFF2CE6C8);
const _kCapsuleAmber = Color(0xFFFFB84D);

class _CapsuleAuroraBackdrop extends StatelessWidget {
  const _CapsuleAuroraBackdrop({
    required this.animation,
    required this.accent,
    required this.pageIndex,
    required this.reduceMotion,
  });

  final Animation<double> animation;
  final Color accent;
  final int pageIndex;
  final bool reduceMotion;

  @override
  Widget build(BuildContext context) {
    final palette = [
      (accent, _kCapsuleViolet),
      (_kCapsuleRose, _kCapsuleAmber),
      (_kCapsuleTeal, accent),
      (_kCapsuleViolet, _kCapsuleRose),
      (_kCapsuleAmber, _kCapsuleTeal),
    ];
    final pair = palette[pageIndex % palette.length];

    return IgnorePointer(
      child: AnimatedBuilder(
        animation: animation,
        builder: (context, _) {
          final a = reduceMotion ? 0.0 : animation.value * 2 * math.pi;
          return Stack(
            children: [
              Positioned(
                left: -50 + 36 * math.sin(a),
                top: 20 + 24 * math.cos(a),
                child: _AuroraOrb(color: pair.$1.withValues(alpha: 0.24), size: 220),
              ),
              Positioned(
                right: -60 + 30 * math.cos(a),
                bottom: 40 + 28 * math.sin(a),
                child: _AuroraOrb(color: pair.$2.withValues(alpha: 0.20), size: 240),
              ),
            ],
          );
        },
      ),
    );
  }
}

class _AuroraOrb extends StatelessWidget {
  const _AuroraOrb({required this.color, required this.size});

  final Color color;
  final double size;

  @override
  Widget build(BuildContext context) {
    return Container(
      width: size,
      height: size,
      decoration: BoxDecoration(
        shape: BoxShape.circle,
        gradient: RadialGradient(
          colors: [color, color.withValues(alpha: 0.0)],
        ),
      ),
    );
  }
}

class _CapsuleSlideFrame extends StatelessWidget {
  const _CapsuleSlideFrame({
    required this.accent,
    required this.child,
    this.scrollable = true,
  });

  final Color accent;
  final Widget child;
  final bool scrollable;

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: const EdgeInsets.fromLTRB(
        AppSpacing.s16,
        AppSpacing.s4,
        AppSpacing.s16,
        AppSpacing.s12,
      ),
      child: Container(
        width: double.infinity,
        decoration: BoxDecoration(
          gradient: LinearGradient(
            begin: Alignment.topLeft,
            end: Alignment.bottomRight,
            colors: [
              accent.withValues(alpha: 0.16),
              _kCapsuleViolet.withValues(alpha: 0.08),
              Colors.black.withValues(alpha: 0.28),
            ],
          ),
          borderRadius: BorderRadius.circular(AppRadius.x5l),
          border: Border.all(
            color: Colors.white.withValues(alpha: 0.14),
            width: 1.1,
          ),
        ),
        padding: const EdgeInsets.all(AppSpacing.s22),
        child: scrollable
            ? LayoutBuilder(
                builder: (context, constraints) => SingleChildScrollView(
                  child: ConstrainedBox(
                    constraints: BoxConstraints(minHeight: constraints.maxHeight),
                    child: child,
                  ),
                ),
              )
            : child,
      ),
    );
  }
}

class _CapsuleReveal extends StatelessWidget {
  const _CapsuleReveal({required this.child, this.delayMs = 0});

  final Widget child;
  final int delayMs;

  @override
  Widget build(BuildContext context) {
    if (MediaQuery.disableAnimationsOf(context)) return child;
    return TweenAnimationBuilder<double>(
      tween: Tween(begin: 0, end: 1),
      duration: Duration(milliseconds: 320 + delayMs),
      curve: AppCurves.standard,
      builder: (context, v, c) {
        final t = delayMs == 0
            ? v
            : ((v * (320 + delayMs) - delayMs) / 320).clamp(0.0, 1.0);
        return Opacity(
          opacity: t,
          child: Transform.translate(
            offset: Offset(0, (1 - t) * 14),
            child: c,
          ),
        );
      },
      child: child,
    );
  }
}

class _CapsuleEyebrow extends StatelessWidget {
  const _CapsuleEyebrow({required this.label, required this.accent, this.icon});

  final String label;
  final Color accent;
  final IconData? icon;

  @override
  Widget build(BuildContext context) {
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 5),
      decoration: BoxDecoration(
        color: accent.withValues(alpha: 0.14),
        borderRadius: BorderRadius.circular(999),
        border: Border.all(color: accent.withValues(alpha: 0.32)),
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          if (icon != null) ...[
            Icon(icon, color: accent, size: 12),
            const SizedBox(width: 6),
          ],
          Text(
            label,
            style: TextStyle(
              color: accent,
              letterSpacing: 1.2,
              fontSize: 11,
              fontWeight: FontWeight.w800,
            ),
          ),
        ],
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

    return _CapsuleSlideFrame(
      accent: accent,
      child: Column(
        mainAxisAlignment: MainAxisAlignment.center,
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          _CapsuleReveal(
            child: _CapsuleEyebrow(
              label: data.period.label.toUpperCase(),
              accent: accent,
              icon: LucideIcons.clock,
            ),
          ),
          const SizedBox(height: 16),
          _CapsuleReveal(
            delayMs: 70,
            child: TweenAnimationBuilder<double>(
              tween: Tween(
                begin: 0,
                end: hours >= 1 ? hours : mins.toDouble(),
              ),
              duration: MediaQuery.disableAnimationsOf(context)
                  ? Duration.zero
                  : AppDurations.extraLong1,
              curve: AppCurves.standard,
              builder: (context, val, _) => Text(
                hours >= 1
                    ? '${val.toStringAsFixed(1)} hrs'
                    : '${val.round()} mins',
                style: const TextStyle(
                  color: Colors.white,
                  fontSize: 44,
                  fontWeight: FontWeight.w800,
                  letterSpacing: -1.0,
                  height: 1.0,
                ),
              ),
            ),
          ),
          const SizedBox(height: 8),
          _CapsuleReveal(
            delayMs: 120,
            child: Text(
              'across ${data.totalPlays} plays and ${data.uniqueSongs} unique songs',
              style: const TextStyle(color: Colors.white70, fontSize: 14.5),
            ),
          ),
          const SizedBox(height: 24),
          _CapsuleReveal(
            delayMs: 180,
            child: Container(
              padding: const EdgeInsets.all(16),
              decoration: BoxDecoration(
                gradient: LinearGradient(
                  colors: [
                    accent.withValues(alpha: 0.14),
                    _kCapsuleViolet.withValues(alpha: 0.12),
                  ],
                ),
                borderRadius: BorderRadius.circular(AppRadius.xxxl),
                border: Border.all(color: accent.withValues(alpha: 0.32)),
              ),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Row(
                    children: [
                      Icon(LucideIcons.globe, color: _kCapsuleTeal, size: 17),
                      const SizedBox(width: 8),
                      Expanded(
                        child: Text(
                          '${b.percentileHeadline} Listener Globally',
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: const TextStyle(
                            color: Colors.white,
                            fontSize: 15.5,
                            fontWeight: FontWeight.w700,
                          ),
                        ),
                      ),
                    ],
                  ),
                  const SizedBox(height: 10),
                  ClipRRect(
                    borderRadius: BorderRadius.circular(AppRadius.pill),
                    child: SizedBox(
                      height: 6,
                      child: Stack(
                        children: [
                          Container(color: Colors.white12),
                          FractionallySizedBox(
                            widthFactor: (hours / (b.globalAverageHours * 2))
                                .clamp(0.12, 1.0),
                            child: Container(
                              decoration: BoxDecoration(
                                gradient: LinearGradient(
                                  colors: [accent, _kCapsuleRose, _kCapsuleTeal],
                                ),
                              ),
                            ),
                          ),
                        ],
                      ),
                    ),
                  ),
                  const SizedBox(height: 10),
                  Text(
                    'Your ${hours.toStringAsFixed(1)}h vs. ~${b.globalAverageHours.round()}h global average.',
                    style: const TextStyle(color: Colors.white70, fontSize: 12.5),
                  ),
                  const SizedBox(height: 6),
                  Text(
                    b.benchmarkSourceNote,
                    style: const TextStyle(color: Colors.white38, fontSize: 11),
                  ),
                ],
              ),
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

    return _CapsuleSlideFrame(
      accent: accent,
      child: Column(
        mainAxisAlignment: MainAxisAlignment.center,
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          _CapsuleReveal(
            child: _CapsuleEyebrow(
              label: 'YOUR #1 ARTIST',
              accent: accent,
              icon: LucideIcons.crown,
            ),
          ),
          const SizedBox(height: 16),
          _CapsuleReveal(
            delayMs: 70,
            child: Row(
              children: [
                if (top?.artPath != null) ...[
                  Container(
                    width: 68,
                    height: 68,
                    padding: const EdgeInsets.all(2.5),
                    decoration: BoxDecoration(
                      shape: BoxShape.circle,
                      gradient: LinearGradient(
                        colors: [accent, _kCapsuleRose, _kCapsuleAmber],
                      ),
                    ),
                    child: ClipOval(
                      child: OptimizedImage(
                        imagePath: top!.artPath,
                        fit: BoxFit.cover,
                      ),
                    ),
                  ),
                  const SizedBox(width: 14),
                ],
                Expanded(
                  child: Text(
                    top?.artist ?? 'Your Library',
                    maxLines: 2,
                    overflow: TextOverflow.ellipsis,
                    style: const TextStyle(
                      color: Colors.white,
                      fontSize: 30,
                      fontWeight: FontWeight.w800,
                      letterSpacing: -0.6,
                      height: 1.1,
                    ),
                  ),
                ),
              ],
            ),
          ),
          if (top != null) ...[
            const SizedBox(height: 10),
            Container(
              padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 6),
              decoration: BoxDecoration(
                color: Colors.white.withValues(alpha: 0.07),
                borderRadius: BorderRadius.circular(999),
              ),
              child: Text(
                '${top.listened.inMinutes} mins • ${top.playCount} plays'
                '${artistPct != null ? ' • Top ${artistPct < 1 ? artistPct.toStringAsFixed(1) : artistPct.round()}%' : ''}',
                style: const TextStyle(color: Colors.white70, fontSize: 12.5),
              ),
            ),
          ],
          const SizedBox(height: 20),
          for (var i = 1; i < data.topArtists.length; i++)
            Container(
              margin: const EdgeInsets.only(bottom: 8),
              padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 10),
              decoration: BoxDecoration(
                color: Colors.white.withValues(alpha: 0.05),
                borderRadius: BorderRadius.circular(999),
                border: Border.all(color: Colors.white.withValues(alpha: 0.06)),
              ),
              child: Row(
                children: [
                  Text(
                    '#${i + 1}',
                    style: TextStyle(
                      color: accent,
                      fontWeight: FontWeight.w800,
                      fontSize: 13,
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
                        fontSize: 14,
                        fontWeight: FontWeight.w600,
                      ),
                    ),
                  ),
                  Text(
                    '${data.topArtists[i].listened.inMinutes}m',
                    style: const TextStyle(color: Colors.white54, fontSize: 12.5),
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
    return _CapsuleSlideFrame(
      accent: accent,
      child: Column(
        mainAxisAlignment: MainAxisAlignment.center,
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          _CapsuleReveal(
            child: _CapsuleEyebrow(
              label: 'YOUR TOP TRACKS',
              accent: accent,
              icon: LucideIcons.flame,
            ),
          ),
          const SizedBox(height: 10),
          const _CapsuleReveal(
            delayMs: 50,
            child: Text(
              'Songs That Defined It',
              style: TextStyle(
                color: Colors.white,
                fontSize: 25,
                fontWeight: FontWeight.w800,
                letterSpacing: -0.4,
              ),
            ),
          ),
          const SizedBox(height: 14),
          if (top5.isNotEmpty) ...[
            // Spotify Wrapped-style #1 Hero Track Spotlight
            _CapsuleReveal(
              delayMs: 100,
              child: Container(
                margin: const EdgeInsets.only(bottom: 10),
                padding: const EdgeInsets.all(12),
                decoration: BoxDecoration(
                  gradient: LinearGradient(
                    colors: [
                      accent.withValues(alpha: 0.28),
                      _kCapsuleRose.withValues(alpha: 0.18),
                    ],
                  ),
                  borderRadius: BorderRadius.circular(AppRadius.xxxl),
                  border: Border.all(
                    color: accent.withValues(alpha: 0.55),
                    width: 1.2,
                  ),
                ),
                child: Row(
                  children: [
                    SongArtwork(
                      song: top5.first.song,
                      size: 48,
                      borderRadius: BorderRadius.circular(AppRadius.pill),
                      cacheWidth: 160,
                      cacheHeight: 160,
                    ),
                    const SizedBox(width: 12),
                    Expanded(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Text(
                            '#1 ON REPEAT',
                            style: TextStyle(
                              color: accent,
                              fontSize: 10,
                              fontWeight: FontWeight.w800,
                              letterSpacing: 1.0,
                            ),
                          ),
                          const SizedBox(height: 2),
                          Text(
                            top5.first.displayTitle,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: const TextStyle(
                              color: Colors.white,
                              fontWeight: FontWeight.w800,
                              fontSize: 15,
                            ),
                          ),
                          Text(
                            '${top5.first.displayArtist} • ${top5.first.playCount} plays',
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: const TextStyle(
                              color: Colors.white70,
                              fontSize: 12,
                            ),
                          ),
                        ],
                      ),
                    ),
                    const SizedBox(width: 8),
                    _MiniEqualizer(color: accent),
                  ],
                ),
              ),
            ),
          ],
          for (var i = 1; i < top5.length; i++)
            _CapsuleReveal(
              delayMs: 120 + i * 45,
              child: Container(
                margin: const EdgeInsets.only(bottom: 7),
                padding: const EdgeInsets.symmetric(
                  horizontal: 12,
                  vertical: 8,
                ),
                decoration: BoxDecoration(
                  color: Colors.white.withValues(alpha: 0.05),
                  borderRadius: BorderRadius.circular(AppRadius.pill),
                  border: Border.all(
                    color: Colors.white.withValues(alpha: 0.07),
                  ),
                ),
                child: Row(
                  children: [
                    Text(
                      '#${i + 1}',
                      style: TextStyle(
                        color: [
                          _kCapsuleTeal,
                          _kCapsuleRose,
                          _kCapsuleAmber,
                          _kCapsuleViolet,
                        ][(i - 1) % 4],
                        fontWeight: FontWeight.w800,
                        fontSize: 12.5,
                      ),
                    ),
                    const SizedBox(width: 10),
                    SongArtwork(
                      song: top5[i].song,
                      size: 32,
                      borderRadius: BorderRadius.circular(AppRadius.pill),
                      cacheWidth: 112,
                      cacheHeight: 112,
                    ),
                    const SizedBox(width: 10),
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
                              fontSize: 13,
                            ),
                          ),
                          Text(
                            top5[i].displayArtist,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: const TextStyle(
                              color: Colors.white54,
                              fontSize: 11,
                            ),
                          ),
                        ],
                      ),
                    ),
                    const SizedBox(width: 8),
                    Container(
                      padding: const EdgeInsets.symmetric(
                        horizontal: 8,
                        vertical: 3,
                      ),
                      decoration: BoxDecoration(
                        color: Colors.white.withValues(alpha: 0.08),
                        borderRadius: BorderRadius.circular(AppRadius.pill),
                      ),
                      child: Text(
                        '${top5[i].playCount}×',
                        style: const TextStyle(
                          color: Colors.white70,
                          fontSize: 11,
                          fontWeight: FontWeight.w600,
                        ),
                      ),
                    ),
                  ],
                ),
              ),
            ),
        ],
      ),
    );
  }
}

class _MiniEqualizer extends StatefulWidget {
  const _MiniEqualizer({required this.color});

  final Color color;

  @override
  State<_MiniEqualizer> createState() => _MiniEqualizerState();
}

class _MiniEqualizerState extends State<_MiniEqualizer>
    with SingleTickerProviderStateMixin {
  late final AnimationController _controller;

  @override
  void initState() {
    super.initState();
    _controller = AnimationController(
      vsync: this,
      duration: const Duration(milliseconds: 900),
    )..repeat(reverse: true);
  }

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final reduce = MediaQuery.disableAnimationsOf(context);
    if (reduce && _controller.isAnimating) {
      _controller.stop();
    } else if (!reduce && !_controller.isAnimating) {
      _controller.repeat(reverse: true);
    }
    return AnimatedBuilder(
      animation: _controller,
      builder: (context, _) {
        final v = reduce ? 0.6 : _controller.value;
        final bars = [
          0.4 + 0.6 * math.sin(v * math.pi),
          0.3 + 0.7 * math.cos(v * math.pi * 0.8),
          0.5 + 0.5 * math.sin((1 - v) * math.pi),
          0.35 + 0.65 * math.cos((1 - v) * math.pi * 0.6),
        ];
        return SizedBox(
          width: 22,
          height: 20,
          child: Row(
            mainAxisAlignment: MainAxisAlignment.spaceBetween,
            crossAxisAlignment: CrossAxisAlignment.end,
            children: [
              for (final h in bars)
                Container(
                  width: 3.5,
                  height: (6 + 14 * h.abs()).clamp(5.0, 20.0),
                  decoration: BoxDecoration(
                    color: widget.color,
                    borderRadius: BorderRadius.circular(AppRadius.pill),
                  ),
                ),
            ],
          ),
        );
      },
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

    return _CapsuleSlideFrame(
      accent: accent,
      child: Column(
        mainAxisAlignment: MainAxisAlignment.center,
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          _CapsuleEyebrow(
            label: data.usedAi ? 'AI LISTENING PERSONA' : 'YOUR LISTENING VIBE',
            accent: accent,
            icon: LucideIcons.sparkles,
          ),
          const SizedBox(height: 14),
          Text(
            title,
            style: const TextStyle(
              color: Colors.white,
              fontSize: 28,
              fontWeight: FontWeight.w800,
              letterSpacing: -0.5,
              height: 1.1,
            ),
          ),
          const SizedBox(height: 12),
          Text(
            blurb,
            style: const TextStyle(
              color: Colors.white70,
              fontSize: 14,
              height: 1.45,
            ),
          ),
          const SizedBox(height: 18),
          if (data.topGenres.isNotEmpty)
            Wrap(
              spacing: 8,
              runSpacing: 8,
              children: [
                for (var idx = 0; idx < data.topGenres.length; idx++)
                  Container(
                    padding: const EdgeInsets.symmetric(
                      horizontal: 13,
                      vertical: 6,
                    ),
                    decoration: BoxDecoration(
                      gradient: LinearGradient(
                        colors: [
                          [accent, _kCapsuleRose, _kCapsuleViolet, _kCapsuleTeal, _kCapsuleAmber][idx % 5]
                              .withValues(alpha: 0.24),
                          Colors.white.withValues(alpha: 0.06),
                        ],
                      ),
                      borderRadius: BorderRadius.circular(AppRadius.pill),
                      border: Border.all(
                        color: [accent, _kCapsuleRose, _kCapsuleViolet, _kCapsuleTeal, _kCapsuleAmber][idx % 5]
                            .withValues(alpha: 0.45),
                      ),
                    ),
                    child: Text(
                      data.topGenres[idx].genre,
                      style: const TextStyle(
                        color: Colors.white,
                        fontSize: 12,
                        fontWeight: FontWeight.w700,
                      ),
                    ),
                  ),
              ],
            ),
          const SizedBox(height: 16),
          Row(
            children: [
              Expanded(
                child: _QuickStatPill(
                  label: 'STREAK',
                  value: '${data.longestStreakDays}d',
                  color: _kCapsuleAmber,
                ),
              ),
              const SizedBox(width: 8),
              Expanded(
                child: _QuickStatPill(
                  label: 'PEAK ERA',
                  value: data.peakDayPart,
                  color: _kCapsuleTeal,
                ),
              ),
              const SizedBox(width: 8),
              Expanded(
                child: _QuickStatPill(
                  label: 'ARTISTS',
                  value: '${data.uniqueArtists}',
                  color: _kCapsuleRose,
                ),
              ),
            ],
          ),
        ],
      ),
    );
  }
}

class _QuickStatPill extends StatelessWidget {
  const _QuickStatPill({
    required this.label,
    required this.value,
    required this.color,
  });

  final String label;
  final String value;
  final Color color;

  @override
  Widget build(BuildContext context) {
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 9),
      decoration: BoxDecoration(
        color: color.withValues(alpha: 0.12),
        borderRadius: BorderRadius.circular(AppRadius.xl),
        border: Border.all(color: color.withValues(alpha: 0.30)),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(
            label,
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: TextStyle(
              color: color,
              fontSize: 9.5,
              fontWeight: FontWeight.w800,
              letterSpacing: 0.8,
            ),
          ),
          const SizedBox(height: 2),
          Text(
            value,
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: const TextStyle(
              color: Colors.white,
              fontSize: 14,
              fontWeight: FontWeight.w800,
            ),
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
    return _CapsuleSlideFrame(
      accent: accent,
      scrollable: false,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Align(
            alignment: Alignment.centerLeft,
            child: _CapsuleEyebrow(
              label: 'BYOK METADATA CLEANUP',
              accent: accent,
              icon: LucideIcons.wandSparkles,
            ),
          ),
          const SizedBox(height: 10),
          Text(
            'Identified ${suggestions.length} messy offline track(s)',
            style: const TextStyle(
              color: Colors.white,
              fontSize: 19,
              fontWeight: FontWeight.w800,
            ),
          ),
          const SizedBox(height: 4),
          const Text(
            'Saving cleaned titles & artists saves AI tokens in future recaps.',
            style: TextStyle(color: Colors.white60, fontSize: 12),
          ),
          const SizedBox(height: 10),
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
              shape: const StadiumBorder(),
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
      padding: const EdgeInsets.fromLTRB(16, 4, 16, 12),
      child: Column(
        children: [
          Expanded(
            child: RepaintBoundary(
              key: shareKey,
              child: Container(
                width: double.infinity,
                padding: const EdgeInsets.all(22),
                decoration: BoxDecoration(
                  gradient: LinearGradient(
                    begin: Alignment.topLeft,
                    end: Alignment.bottomRight,
                    colors: [
                      accent.withValues(alpha: 0.34),
                      _kCapsuleViolet.withValues(alpha: 0.28),
                      const Color(0xFF161324),
                      const Color(0xFF0E1018),
                    ],
                  ),
                  borderRadius: BorderRadius.circular(AppRadius.x5l),
                  border: Border.all(
                    color: accent.withValues(alpha: 0.38),
                    width: 1.2,
                  ),
                ),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Row(
                      children: [
                        _CapsuleEyebrow(
                          label: 'LOOPER • ${data.period.label.toUpperCase()}',
                          accent: accent,
                          icon: LucideIcons.disc3,
                        ),
                        const Spacer(),
                        if (data.topSongs.isNotEmpty)
                          SongArtwork(
                            song: data.topSongs.first.song,
                            size: 38,
                            borderRadius: BorderRadius.circular(AppRadius.pill),
                            cacheWidth: 128,
                            cacheHeight: 128,
                          ),
                      ],
                    ),
                    const SizedBox(height: 14),
                    Text(
                      '$hours hrs • ${data.globalBenchmark.percentileHeadline} Globally',
                      style: const TextStyle(
                        color: Colors.white,
                        fontSize: 20,
                        fontWeight: FontWeight.w800,
                        letterSpacing: -0.3,
                      ),
                    ),
                    const SizedBox(height: 14),
                    // Spotify Wrapped-style 2-column Top Artists & Top Songs card
                    Row(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Expanded(
                          child: Column(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              Text(
                                'TOP ARTISTS',
                                style: TextStyle(
                                  color: accent,
                                  fontSize: 10.5,
                                  fontWeight: FontWeight.w800,
                                  letterSpacing: 1.0,
                                ),
                              ),
                              const SizedBox(height: 8),
                              for (var i = 0;
                                  i < data.topArtists.take(5).length;
                                  i++)
                                Padding(
                                  padding: const EdgeInsets.only(bottom: 5),
                                  child: Text(
                                    '${i + 1}. ${data.topArtists[i].artist}',
                                    maxLines: 1,
                                    overflow: TextOverflow.ellipsis,
                                    style: const TextStyle(
                                      color: Colors.white,
                                      fontSize: 12,
                                      fontWeight: FontWeight.w600,
                                    ),
                                  ),
                                ),
                            ],
                          ),
                        ),
                        const SizedBox(width: 12),
                        Expanded(
                          child: Column(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              const Text(
                                'TOP SONGS',
                                style: TextStyle(
                                  color: _kCapsuleTeal,
                                  fontSize: 10.5,
                                  fontWeight: FontWeight.w800,
                                  letterSpacing: 1.0,
                                ),
                              ),
                              const SizedBox(height: 8),
                              for (var i = 0;
                                  i < data.topSongs.take(5).length;
                                  i++)
                                Padding(
                                  padding: const EdgeInsets.only(bottom: 5),
                                  child: Text(
                                    '${i + 1}. ${data.topSongs[i].displayTitle}',
                                    maxLines: 1,
                                    overflow: TextOverflow.ellipsis,
                                    style: const TextStyle(
                                      color: Colors.white,
                                      fontSize: 12,
                                      fontWeight: FontWeight.w600,
                                    ),
                                  ),
                                ),
                            ],
                          ),
                        ),
                      ],
                    ),
                    const Spacer(),
                    if (data.aiPersonalityTitle != null)
                      Container(
                        padding: const EdgeInsets.symmetric(
                          horizontal: 10,
                          vertical: 5,
                        ),
                        decoration: BoxDecoration(
                          color: _kCapsuleRose.withValues(alpha: 0.16),
                          borderRadius: BorderRadius.circular(AppRadius.pill),
                        ),
                        child: Text(
                          'VIBE: ${data.aiPersonalityTitle!}',
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: const TextStyle(
                            color: Colors.white,
                            fontSize: 11,
                            fontWeight: FontWeight.w700,
                          ),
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
                  style: OutlinedButton.styleFrom(
                    shape: const StadiumBorder(),
                    side: BorderSide(color: Colors.white.withValues(alpha: 0.22)),
                    padding: const EdgeInsets.symmetric(vertical: 12),
                  ),
                  icon: const Icon(LucideIcons.share2, size: 16),
                  label: FittedBox(
                    fit: BoxFit.scaleDown,
                    child: Text(sharing ? 'Sharing...' : 'Share Capsule'),
                  ),
                ),
              ),
              const SizedBox(width: 10),
              Expanded(
                child: FilledButton.icon(
                  onPressed: onPlayTop,
                  style: FilledButton.styleFrom(
                    backgroundColor: accent,
                    foregroundColor: Colors.black,
                    shape: const StadiumBorder(),
                    padding: const EdgeInsets.symmetric(vertical: 12),
                  ),
                  icon: const Icon(LucideIcons.play, size: 16),
                  label: const FittedBox(
                    fit: BoxFit.scaleDown,
                    child: Text(
                      'Play Top Mix',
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
  }
}
