import 'package:looper_player/core/motion/looper_scroll_physics.dart';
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
      _RewindCapsuleBanner(accent: accent, snapshot: snapshot),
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

class _RewindCapsuleBanner extends StatelessWidget {
  const _RewindCapsuleBanner({required this.accent, required this.snapshot});

  final Color accent;
  final AnalyzeSnapshot snapshot;

  @override
  Widget build(BuildContext context) {
    final now = DateTime.now();
    final topSong =
        snapshot.topSongs.isNotEmpty ? snapshot.topSongs.first : null;
    final topArtist =
        snapshot.topArtists.isNotEmpty ? snapshot.topArtists.first : null;
    final artistUrl = topArtist?.imageUrl;
    final isArtistNetwork =
        artistUrl != null &&
        (artistUrl.startsWith('http://') || artistUrl.startsWith('https://'));

    return Container(
      padding: const EdgeInsets.fromLTRB(16, 16, 16, 14),
      decoration: BoxDecoration(
        gradient: LinearGradient(
          begin: Alignment.topLeft,
          end: Alignment.bottomRight,
          colors: [
            accent.withValues(alpha: 0.28),
            const Color(0xFF1D1630).withValues(alpha: 0.94),
            const Color(0xFF101018).withValues(alpha: 0.96),
          ],
        ),
        borderRadius: BorderRadius.circular(AppRadius.x6l),
        border: Border.all(color: accent.withValues(alpha: 0.42), width: 1.15),
        boxShadow: [
          BoxShadow(
            color: accent.withValues(alpha: 0.16),
            blurRadius: 22,
            offset: const Offset(0, 8),
          ),
        ],
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Row(
            children: [
              // Cover art + overlapping artist avatar capsule stack
              SizedBox(
                width: 56,
                height: 54,
                child: Stack(
                  clipBehavior: Clip.none,
                  children: [
                    Container(
                      width: 50,
                      height: 50,
                      decoration: BoxDecoration(
                        shape: BoxShape.circle,
                        color: accent.withValues(alpha: 0.18),
                        border: Border.all(
                          color: accent.withValues(alpha: 0.55),
                          width: 1.5,
                        ),
                      ),
                      child: ClipOval(
                        child: topSong != null
                            ? SongArtwork(
                                song: topSong.song,
                                size: 50,
                                borderRadius: BorderRadius.circular(999),
                                cacheWidth: 160,
                                cacheHeight: 160,
                              )
                            : Icon(LucideIcons.disc3, color: accent, size: 22),
                      ),
                    ),
                    if (topArtist != null)
                      Positioned(
                        right: 0,
                        bottom: 0,
                        child: Container(
                          width: 24,
                          height: 24,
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
                                    imageUrl: isArtistNetwork ? artistUrl : null,
                                    imagePath: artistUrl != null && !isArtistNetwork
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
              const SizedBox(width: 12),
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
                        const SizedBox(width: 6),
                        Container(
                          padding: const EdgeInsets.symmetric(
                            horizontal: 8,
                            vertical: 3,
                          ),
                          decoration: BoxDecoration(
                            color: accent.withValues(alpha: 0.16),
                            borderRadius: BorderRadius.circular(999),
                            border: Border.all(
                              color: accent.withValues(alpha: 0.35),
                            ),
                          ),
                          child: Row(
                            mainAxisSize: MainAxisSize.min,
                            children: [
                              Icon(LucideIcons.sparkles, color: accent, size: 11),
                              const SizedBox(width: 4),
                              Text(
                                'CAPSULE',
                                style: TextStyle(
                                  color: accent,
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
                      style: const TextStyle(color: Colors.white70, fontSize: 12),
                    ),
                  ],
                ),
              ),
            ],
          ),
          const SizedBox(height: 13),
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
                    padding: const EdgeInsets.symmetric(vertical: 10),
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
              const SizedBox(width: 10),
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
                    side: BorderSide(color: Colors.white.withValues(alpha: 0.22)),
                    shape: const StadiumBorder(),
                    padding: const EdgeInsets.symmetric(vertical: 10),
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
    );
  }
}
