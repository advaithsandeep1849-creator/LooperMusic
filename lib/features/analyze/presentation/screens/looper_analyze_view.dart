import 'dart:math' as math;

import 'package:looper_player/core/motion/looper_scroll_physics.dart';
import 'package:looper_player/core/motion/pause_when_offscreen.dart';
import 'package:looper_player/core/utils/ui_utils.dart';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:looper_player/core/theme/app_fonts.dart';
import 'package:looper_player/core/providers/navigation_provider.dart';
import 'package:looper_player/features/analyze/domain/analyze_models.dart';
import 'package:looper_player/features/analyze/presentation/providers/analyze_notifier.dart';
import 'package:looper_player/features/analyze/presentation/widgets/analyze_activity_heatmap.dart';
import 'package:looper_player/features/analyze/presentation/widgets/analyze_genre_donut.dart';
import 'package:looper_player/features/analyze/presentation/widgets/analyze_hero_card.dart';
import 'package:looper_player/features/analyze/presentation/widgets/analyze_highlights.dart';
import 'package:looper_player/features/analyze/presentation/widgets/analyze_overview.dart';
import 'package:looper_player/features/analyze/presentation/widgets/analyze_top_albums_section.dart';
import 'package:looper_player/features/analyze/presentation/widgets/analyze_top_artists_section.dart';
import 'package:looper_player/features/analyze/presentation/widgets/analyze_top_songs_section.dart';
import 'package:looper_player/features/analyze/domain/rewind_capsule_models.dart';
import 'package:looper_player/features/analyze/presentation/widgets/analyze_trend_chart.dart';
import 'package:looper_player/features/analyze/presentation/widgets/rewind_capsule_sheet.dart';
import 'package:looper_player/features/analyze/presentation/widgets/staggered_reveal.dart';
import 'package:looper_player/features/playback/presentation/providers/playback/playback_notifier.dart';
import 'package:looper_player/ui/android/widgets/premium_section.dart';
import 'package:looper_player/ui/widgets/common/empty_state_card.dart';
import 'package:looper_player/ui/widgets/common/optimized_image.dart';
import 'package:looper_player/ui/widgets/common/song_artwork.dart';
import 'package:lucide_icons_flutter/lucide_icons.dart';
import 'package:looper_player/core/utils/l10n.dart';
import 'package:looper_player/core/services/haptics/app_haptics.dart';

import 'package:looper_player/core/theme/app_tokens.dart';

/// Looper Analyze — a personal listening "report card": top played songs,
/// top artists/albums/genres, and time-based insights (trend, streaks,
/// activity pattern) derived from [analyzeSnapshotProvider].
class LooperAnalyzeView extends ConsumerWidget {
  const LooperAnalyzeView({super.key});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final snapshot = ref.watch(analyzeSnapshotProvider);
    final accent = Theme.of(context).colorScheme.primary;
    return PopScope(
      canPop: true,
      onPopInvokedWithResult: (didPop, result) {
        if (didPop &&
            ref.read(appNavigationProvider).activeItem == NavItem.analyze) {
          ref.read(appNavigationProvider.notifier).goBack();
        }
      },
      child: Material(
        color: Colors.transparent,
        child: Scaffold(
          backgroundColor: Colors.black,
          body: Stack(
            children: [
              SafeArea(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    _Header(snapshot: snapshot),
                    Expanded(
                      child: snapshot.hasHistory
                          ? _AnalyzeBody(snapshot: snapshot, accent: accent)
                          : EmptyStateCard(
                              icon: LucideIcons.barChart3,
                              title: context.l10n.noListeningHistoryYet,
                              subtitle: context.l10n.noListeningHistoryYetDesc,
                              accentColor: accent,
                            ),
                    ),
                  ],
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

class _Header extends ConsumerWidget {
  final AnalyzeSnapshot snapshot;
  const _Header({required this.snapshot});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    return Padding(
      padding: const EdgeInsets.fromLTRB(
        AppSpacing.s16,
        AppSpacing.s16,
        AppSpacing.s16,
        AppSpacing.s12,
      ),
      child: Row(
        children: [
          PremiumSection(
            borderRadius: BorderRadius.circular(AppRadius.xxxl),
            width: 48,
            height: 48,
            useExpanded: false,
            forceNoBlur: true,
            onTap: () {
              AppHaptics.light();
              ref.read(appNavigationProvider.notifier).goBack();
            },
            child: const Icon(
              LucideIcons.arrowLeft,
              color: Colors.white,
              size: 20,
            ),
          ),
          const SizedBox(width: AppSpacing.s14),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              mainAxisSize: MainAxisSize.min,
              children: [
                Text(
                  context.l10n.looperAnalyze,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: AppFonts.jostStyle(
                    color: Colors.white,
                    fontSize: 22,
                    fontWeight: FontWeight.bold,
                    letterSpacing: -0.5,
                  ),
                ),
                if (snapshot.hasHistory)
                  Text(
                    context.l10n.analyzePlaysAndSongs(
                      snapshot.totalPlays,
                      snapshot.uniqueSongsPlayed,
                    ),
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: AppFonts.jostStyle(
                      color: Colors.white.withValues(alpha: 0.5),
                      fontSize: 12,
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

class _AnalyzeBody extends ConsumerWidget {
  final AnalyzeSnapshot snapshot;
  final Color accent;
  const _AnalyzeBody({required this.snapshot, required this.accent});

  /// Past this width the report splits into two columns (landscape phones,
  /// tablets); below it, one column.
  static const double _twoColumnWidth = 720;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final topSong = snapshot.topSongs.isNotEmpty
        ? snapshot.topSongs.first
        : null;

    final lead = <Widget>[
      PauseWhenOffscreen(
        child: _RewindCapsuleBanner(accent: accent, snapshot: snapshot),
      ),
      if (topSong != null)
        AnalyzeHeroCard(
          stat: topSong,
          accent: accent,
          onPlay: () => ref
              .read(playbackProvider.notifier)
              .setPlaylist(snapshot.topSongs.map((s) => s.song).toList()),
        ),
      AnalyzeOverview(snapshot: snapshot, accent: accent),
      AnalyzeHighlights(snapshot: snapshot, accent: accent),
      if (snapshot.topSongs.isNotEmpty)
        AnalyzeTopSongsSection(topSongs: snapshot.topSongs, accent: accent),
    ];
    final rest = <Widget>[
      if (snapshot.topArtists.isNotEmpty)
        AnalyzeTopArtistsSection(
          topArtists: snapshot.topArtists,
          accent: accent,
        ),
      AnalyzeTrendChart(dailyCounts: snapshot.dailyCounts, accent: accent),
      if (snapshot.topGenres.isNotEmpty)
        AnalyzeGenreDonut(genres: snapshot.topGenres),
      if (snapshot.topAlbums.isNotEmpty)
        AnalyzeTopAlbumsSection(topAlbums: snapshot.topAlbums, accent: accent),
      AnalyzeActivityHeatmap(grid: snapshot.activityGrid, accent: accent),
    ];

    Widget column(List<Widget> sections, {int delayOffset = 0}) => Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        for (var i = 0; i < sections.length; i++)
          Padding(
            padding: const EdgeInsets.only(bottom: 26),
            child: StaggeredReveal(
              delay: Duration(milliseconds: 60 * (i + delayOffset)),
              child: sections[i],
            ),
          ),
      ],
    );

    final twoColumns = MediaQuery.sizeOf(context).width >= _twoColumnWidth;

    return SingleChildScrollView(
      padding: const EdgeInsets.fromLTRB(
        AppSpacing.s16,
        AppSpacing.s4,
        AppSpacing.s16,
        160,
      ),
      physics: const LooperScrollPhysics(
        parent: AlwaysScrollableScrollPhysics(),
      ),
      child: twoColumns
          ? Row(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Expanded(child: column(lead)),
                const SizedBox(width: AppSpacing.s20),
                Expanded(child: column(rest, delayOffset: 1)),
              ],
            )
          : column([...lead, ...rest]),
    );
  }
}

class _RewindCapsuleBanner extends StatefulWidget {
  const _RewindCapsuleBanner({required this.accent, required this.snapshot});

  final Color accent;
  final AnalyzeSnapshot snapshot;

  @override
  State<_RewindCapsuleBanner> createState() => _RewindCapsuleBannerState();
}

class _RewindCapsuleBannerState extends State<_RewindCapsuleBanner>
    with SingleTickerProviderStateMixin {
  late final AnimationController _controller;

  @override
  void initState() {
    super.initState();
    _controller = AnimationController(
      vsync: this,
      duration: const Duration(seconds: 16),
    )..repeat();
  }

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final accent = widget.accent;
    final snapshot = widget.snapshot;
    final reduceMotion = MediaQuery.disableAnimationsOf(context);
    if (reduceMotion && _controller.isAnimating) {
      _controller.stop();
    } else if (!reduceMotion && !_controller.isAnimating) {
      _controller.repeat();
    }

    final now = DateTime.now();
    final topSong =
        snapshot.topSongs.isNotEmpty ? snapshot.topSongs.first : null;
    final topArtist =
        snapshot.topArtists.isNotEmpty ? snapshot.topArtists.first : null;
    final artistUrl = topArtist?.imageUrl;
    final isArtistNetwork =
        artistUrl != null &&
        (artistUrl.startsWith('http://') || artistUrl.startsWith('https://'));

    const rose = Color(0xFFFF5E9C);
    const violet = Color(0xFF7C5CFF);
    const teal = Color(0xFF2CE6C8);

    return DecoratedBox(
      decoration: BoxDecoration(
        borderRadius: BorderRadius.circular(AppRadius.x6l),
        boxShadow: [
          BoxShadow(
            color: accent.withValues(alpha: 0.18),
            blurRadius: 20,
            offset: const Offset(0, 8),
          ),
          BoxShadow(
            color: violet.withValues(alpha: 0.10),
            blurRadius: 24,
            offset: const Offset(-4, 6),
          ),
        ],
      ),
      child: AnimatedBuilder(
        animation: _controller,
        builder: (context, child) {
          final t = reduceMotion ? 0.0 : _controller.value;
          final angle = t * 2 * math.pi;

          return Container(
            decoration: BoxDecoration(
              borderRadius: BorderRadius.circular(AppRadius.x6l),
              gradient: SweepGradient(
                center: Alignment.center,
                transform: GradientRotation(angle),
                colors: [
                  accent.withValues(alpha: 0.72),
                  rose.withValues(alpha: 0.55),
                  violet.withValues(alpha: 0.65),
                  teal.withValues(alpha: 0.50),
                  accent.withValues(alpha: 0.72),
                ],
              ),
            ),
            padding: const EdgeInsets.all(1.5),
            child: child,
          );
        },
        child: ClipRRect(
          borderRadius: BorderRadius.circular(AppRadius.x6l - 1.5),
          child: Stack(
            children: [
              Positioned.fill(
                child: DecoratedBox(
                  decoration: BoxDecoration(
                    gradient: LinearGradient(
                      begin: Alignment.topLeft,
                      end: Alignment.bottomRight,
                      colors: [
                        Color.lerp(accent, violet, 0.35)!
                            .withValues(alpha: 0.32),
                        const Color(0xFF1A142D).withValues(alpha: 0.95),
                        const Color(0xFF101322).withValues(alpha: 0.97),
                      ],
                    ),
                  ),
                ),
              ),
              Positioned(
                right: -24,
                top: -26,
                child: Container(
                  width: 110,
                  height: 110,
                  decoration: BoxDecoration(
                    shape: BoxShape.circle,
                    gradient: RadialGradient(
                      colors: [
                        rose.withValues(alpha: 0.28),
                        rose.withValues(alpha: 0.0),
                      ],
                    ),
                  ),
                ),
              ),
              Positioned(
                left: -18,
                bottom: -28,
                child: Container(
                  width: 100,
                  height: 100,
                  decoration: BoxDecoration(
                    shape: BoxShape.circle,
                    gradient: RadialGradient(
                      colors: [
                        teal.withValues(alpha: 0.22),
                        teal.withValues(alpha: 0.0),
                      ],
                    ),
                  ),
                ),
              ),
              Padding(
                padding: const EdgeInsets.fromLTRB(
                  AppSpacing.s16,
                  AppSpacing.s16,
                  AppSpacing.s16,
                  AppSpacing.s14,
                ),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    Row(
                      children: [
                        // Spinning vinyl cover-art + overlapping artist avatar
                        RepaintBoundary(
                          child: SizedBox(
                            width: 58,
                            height: 56,
                            child: Stack(
                              clipBehavior: Clip.none,
                              children: [
                                RotationTransition(
                                  turns: reduceMotion
                                      ? const AlwaysStoppedAnimation(0)
                                      : _controller,
                                  child: Container(
                                    width: 52,
                                    height: 52,
                                    padding: const EdgeInsets.all(2),
                                    decoration: BoxDecoration(
                                      shape: BoxShape.circle,
                                      gradient: LinearGradient(
                                        colors: [accent, rose, violet, teal],
                                      ),
                                    ),
                                    child: ClipOval(
                                      child: topSong != null
                                          ? SongArtwork(
                                              song: topSong.song,
                                              size: 48,
                                              borderRadius:
                                                  BorderRadius.circular(
                                                    AppRadius.pill,
                                                  ),
                                              cacheWidth: 160,
                                              cacheHeight: 160,
                                            )
                                          : Container(
                                              color: const Color(0xFF171326),
                                              child: Icon(
                                                LucideIcons.disc3,
                                                color: accent,
                                                size: 22,
                                              ),
                                            ),
                                    ),
                                  ),
                                ),
                                if (topArtist != null)
                                  Positioned(
                                    right: 0,
                                    bottom: 0,
                                    child: Container(
                                      width: 25,
                                      height: 25,
                                      decoration: BoxDecoration(
                                        shape: BoxShape.circle,
                                        color: const Color(0xFF161322),
                                        border: Border.all(
                                          color: const Color(0xFF161322),
                                          width: 2,
                                        ),
                                      ),
                                      child: ClipOval(
                                        child: (topArtist.imageUrl != null ||
                                                topArtist.imagePath != null)
                                            ? OptimizedImage(
                                                imageUrl: isArtistNetwork
                                                    ? artistUrl
                                                    : null,
                                                imagePath: artistUrl != null &&
                                                        !isArtistNetwork
                                                    ? artistUrl
                                                    : topArtist.imagePath,
                                                fit: BoxFit.cover,
                                              )
                                            : Icon(
                                                LucideIcons.mic2,
                                                color: accent,
                                                size: 12,
                                              ),
                                      ),
                                    ),
                                  ),
                              ],
                            ),
                          ),
                        ),
                        const SizedBox(width: AppSpacing.s12),
                        Expanded(
                          child: Column(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              Row(
                                children: [
                                  const Expanded(
                                    child: Text(
                                      'Rewind Capsule',
                                      maxLines: 1,
                                      overflow: TextOverflow.ellipsis,
                                      style: TextStyle(
                                        color: Colors.white,
                                        fontSize: 17,
                                        fontWeight: FontWeight.w800,
                                        letterSpacing: -0.2,
                                      ),
                                    ),
                                  ),
                                  const SizedBox(width: AppSpacing.s6),
                                  Container(
                                    padding: const EdgeInsets.symmetric(
                                      horizontal: AppSpacing.s8,
                                      vertical: 3,
                                    ),
                                    decoration: BoxDecoration(
                                      gradient: LinearGradient(
                                        colors: [
                                          accent.withValues(alpha: 0.25),
                                          rose.withValues(alpha: 0.22),
                                        ],
                                      ),
                                      borderRadius: BorderRadius.circular(
                                        AppRadius.pill,
                                      ),
                                      border: Border.all(
                                        color: Colors.white.withValues(
                                          alpha: 0.22,
                                        ),
                                      ),
                                    ),
                                    child: Row(
                                      mainAxisSize: MainAxisSize.min,
                                      children: [
                                        const Icon(
                                          LucideIcons.sparkles,
                                          color: Colors.white,
                                          size: 11,
                                        ),
                                        const SizedBox(width: 4),
                                        const Text(
                                          'CAPSULE',
                                          style: TextStyle(
                                            color: Colors.white,
                                            fontSize: 9.5,
                                            fontWeight: FontWeight.w800,
                                            letterSpacing: 0.8,
                                          ),
                                        ),
                                      ],
                                    ),
                                  ),
                                ],
                              ),
                              const SizedBox(height: 3),
                              Text(
                                topArtist != null
                                    ? '${snapshot.totalPlays} plays • #1 ${topArtist.name}'
                                    : 'Monthly & yearly listening story',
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
                      ],
                    ),
                    const SizedBox(height: AppSpacing.s13),
                    Row(
                      children: [
                        Expanded(
                          child: FilledButton.icon(
                            onPressed: () {
                              AppHaptics.light();
                              showRewindCapsuleSheet(
                                context,
                                initialPeriod: RewindPeriod(
                                  type: RewindPeriodType.monthly,
                                  year: now.year,
                                  month: now.month,
                                ),
                              );
                            },
                            style: FilledButton.styleFrom(
                              backgroundColor: accent,
                              foregroundColor: Colors.black,
                              shape: const StadiumBorder(),
                              padding: const EdgeInsets.symmetric(
                                vertical: AppSpacing.s10,
                              ),
                            ),
                            icon: const Icon(LucideIcons.calendar, size: 15),
                            label: const Text(
                              'Monthly',
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: TextStyle(fontWeight: FontWeight.w700),
                            ),
                          ),
                        ),
                        const SizedBox(width: AppSpacing.s10),
                        Expanded(
                          child: OutlinedButton.icon(
                            onPressed: () {
                              AppHaptics.light();
                              showRewindCapsuleSheet(
                                context,
                                initialPeriod: RewindPeriod(
                                  type: RewindPeriodType.yearly,
                                  year: now.year,
                                ),
                              );
                            },
                            style: OutlinedButton.styleFrom(
                              foregroundColor: Colors.white,
                              side: BorderSide(
                                color: Colors.white.withValues(alpha: 0.24),
                              ),
                              shape: const StadiumBorder(),
                              padding: const EdgeInsets.symmetric(
                                vertical: AppSpacing.s10,
                              ),
                            ),
                            icon: const Icon(LucideIcons.trophy, size: 15),
                            label: const Text(
                              'Yearly',
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: TextStyle(fontWeight: FontWeight.w600),
                            ),
                          ),
                        ),
                      ],
                    ),
                  ],
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}
