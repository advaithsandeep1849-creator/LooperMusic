import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:looper_player/core/motion/list_wave.dart';
import 'package:looper_player/core/motion/looper_scroll_physics.dart';
import 'package:looper_player/core/providers/collection_navigation.dart';
import 'package:looper_player/core/providers/navigation_provider.dart';
import 'package:looper_player/core/services/haptics/app_haptics.dart';
import 'package:looper_player/core/services/storage/db_service.dart';
import 'package:looper_player/core/theme/app_fonts.dart';
import 'package:looper_player/features/library/presentation/providers/library/library_notifier.dart';
import 'package:looper_player/features/online/data/parsers.dart';
import 'package:looper_player/features/online/presentation/online_providers.dart';
import 'package:looper_player/features/online/presentation/online_widgets.dart';
import 'package:looper_player/features/settings/presentation/providers/settings_notifier.dart';
import 'package:looper_player/l10n/app_localizations.dart';
import 'package:looper_player/ui/widgets/common/empty_state_card.dart';
import 'package:looper_player/ui/widgets/common/filter_pill.dart';
import 'package:looper_player/ui/widgets/common/optimized_image.dart';
import 'package:lucide_icons_flutter/lucide_icons.dart';
import 'library_categories_views.dart';

import 'package:looper_player/core/theme/app_tokens.dart';

enum _ArtistSourceFilter { all, onDevice, youtube }

class ArtistsGridView extends ConsumerStatefulWidget {
  const ArtistsGridView({super.key});

  @override
  ConsumerState<ArtistsGridView> createState() => _ArtistsGridViewState();
}

class _ArtistsGridViewState extends ConsumerState<ArtistsGridView> {
  _ArtistSourceFilter _filter = _ArtistSourceFilter.all;
  bool _listMode = false;

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context)!;
    final sortOptionIndex = ref.watch(
      settingsProvider.select((s) => s.artistSortOptionIndex),
    );
    final sortOption = ArtistSortOption
        .values[sortOptionIndex.clamp(0, ArtistSortOption.values.length - 1)];
    final sortedArtists = ref.watch(artistsSortedProvider(sortOption));
    final songs = ref.watch(libraryProvider.select((s) => s.songs));
    final onlineArtists =
        ref.watch(onlineAccountArtistsProvider).value ??
        const <OnlineCollection>[];
    final accent = ref.watch(settingsProvider.select((s) => s.accent));

    // Single pass for local song counts & most-played spotlight.
    final songCounts = <String, int>{};
    final playCounts = <String, int>{};
    for (final s in songs) {
      final key = (s.artist ?? '').trim().toLowerCase();
      if (key.isEmpty) continue;
      songCounts[key] = (songCounts[key] ?? 0) + 1;
      if (s.playCount > 0) {
        playCounts[key] = (playCounts[key] ?? 0) + s.playCount;
      }
    }

    final showOnline = onlineArtists.isNotEmpty;
    final showLocal =
        _filter == _ArtistSourceFilter.all ||
        _filter == _ArtistSourceFilter.onDevice;
    final showCloud =
        showOnline &&
        (_filter == _ArtistSourceFilter.all ||
            _filter == _ArtistSourceFilter.youtube);

    final q = CategorySearch.of(context);
    final displayLocal = showLocal
        ? [
            for (final a in sortedArtists)
              if (CategorySearch.matches(q, [a.name])) a,
          ]
        : const <Artist>[];

    // Deduplicate online artists that have local counterparts by name.
    final localNames = {for (final a in sortedArtists) a.name.toLowerCase()};
    final displayOnline = showCloud
        ? [
            for (final a in onlineArtists)
              if ((!showLocal || !localNames.contains(a.title.toLowerCase())) &&
                  CategorySearch.matches(q, [a.title]))
                a,
          ]
        : const <OnlineCollection>[];
    if (displayOnline.length > 1) {
      sortOnlineArtistsList(displayOnline, sortOption);
    }

    final totalDisplayCount = displayLocal.length + displayOnline.length;

    if (sortedArtists.isEmpty && onlineArtists.isEmpty) {
      return EmptyStateCard(icon: LucideIcons.user, title: l10n.noArtistsFound);
    }

    // Most played spotlight (local artists with plays, when unfiltered).
    final spotlightArtists =
        <Artist>[
          if (_filter == _ArtistSourceFilter.all && q.isEmpty)
            for (final a in sortedArtists)
              if ((playCounts[a.name.trim().toLowerCase()] ?? 0) > 0) a,
        ]..sort(
          (a, b) => (playCounts[b.name.trim().toLowerCase()] ?? 0).compareTo(
            playCounts[a.name.trim().toLowerCase()] ?? 0,
          ),
        );
    final topSpotlight = spotlightArtists.take(8).toList();

    // Artists open their online page; the song list only when offline.
    void openLocal(Artist artist) {
      final navigation = ref.read(appNavigationProvider.notifier);
      openArtistOnline(
        context,
        artist.name,
        offline: () => navigation.showArtist(artist, subtitle: l10n.artist),
      );
    }

    void openOnline(OnlineCollection artist) {
      AppHaptics.light();
      openOnlineCollection(context, artist);
    }

    return CustomScrollView(
      physics: const AlwaysScrollableScrollPhysics(
        parent: LooperScrollPhysics(),
      ),
      slivers: [
        // Filter pills + Grid/List toggle bar
        SliverToBoxAdapter(
          child: Padding(
            padding: const EdgeInsets.fromLTRB(
              AppSpacing.s18,
              AppSpacing.s10,
              AppSpacing.s18,
              AppSpacing.s12,
            ),
            child: Row(
              children: [
                Expanded(
                  child: showOnline
                      ? SingleChildScrollView(
                          scrollDirection: Axis.horizontal,
                          child: Row(
                            children: [
                              FilterPill(
                                label:
                                    '${l10n.searchFilterAll} (${sortedArtists.length + onlineArtists.length})',
                                isSelected: _filter == _ArtistSourceFilter.all,
                                accent: accent,
                                onTap: () => setState(
                                  () => _filter = _ArtistSourceFilter.all,
                                ),
                              ),
                              const SizedBox(width: AppSpacing.s8),
                              FilterPill(
                                label: 'On Device (${sortedArtists.length})',
                                isSelected:
                                    _filter == _ArtistSourceFilter.onDevice,
                                accent: accent,
                                onTap: () => setState(
                                  () => _filter = _ArtistSourceFilter.onDevice,
                                ),
                              ),
                              const SizedBox(width: AppSpacing.s8),
                              FilterPill(
                                label:
                                    'YouTube Music (${onlineArtists.length})',
                                isSelected:
                                    _filter == _ArtistSourceFilter.youtube,
                                accent: accent,
                                onTap: () => setState(
                                  () => _filter = _ArtistSourceFilter.youtube,
                                ),
                              ),
                            ],
                          ),
                        )
                      : Text(
                          '$totalDisplayCount ${l10n.artists.toLowerCase()}',
                          style: AppFonts.jostStyle(
                            fontSize: 13,
                            fontWeight: FontWeight.w500,
                            color: Colors.white.withValues(alpha: 0.5),
                          ),
                        ),
                ),
                const SizedBox(width: AppSpacing.s10),
                Material(
                  color: Colors.white.withValues(alpha: 0.08),
                  shape: const CircleBorder(),
                  clipBehavior: Clip.antiAlias,
                  child: InkWell(
                    onTap: () {
                      AppHaptics.selection();
                      setState(() => _listMode = !_listMode);
                    },
                    child: SizedBox(
                      width: AppSpacing.s40,
                      height: 40,
                      child: Icon(
                        _listMode ? LucideIcons.layoutGrid : LucideIcons.list,
                        size: 18,
                        color: Colors.white,
                      ),
                    ),
                  ),
                ),
              ],
            ),
          ),
        ),

        // Most Played Spotlight Strip
        if (topSpotlight.length >= 2) ...[
          SliverToBoxAdapter(
            child: Padding(
              padding: const EdgeInsets.fromLTRB(
                AppSpacing.s20,
                AppSpacing.s4,
                AppSpacing.s20,
                AppSpacing.s10,
              ),
              child: Text(
                l10n.mostPlayed.toUpperCase(),
                style: AppFonts.jostStyle(
                  fontSize: 12,
                  fontWeight: FontWeight.w600,
                  letterSpacing: 1.0,
                  color: Colors.white.withValues(alpha: 0.48),
                ),
              ),
            ),
          ),
          SliverToBoxAdapter(
            child: SizedBox(
              height: 68,
              child: ListView.separated(
                scrollDirection: Axis.horizontal,
                padding: const EdgeInsets.symmetric(horizontal: AppSpacing.s18),
                itemCount: topSpotlight.length,
                separatorBuilder: (_, _) =>
                    const SizedBox(width: AppSpacing.s10),
                itemBuilder: (context, i) {
                  final artist = topSpotlight[i];
                  final count =
                      songCounts[artist.name.trim().toLowerCase()] ?? 0;
                  return _SpotlightArtistCard(
                    artist: artist,
                    subtitle: l10n.songsCount(count),
                    onTap: () => openLocal(artist),
                  );
                },
              ),
            ),
          ),
          const SliverToBoxAdapter(child: SizedBox(height: AppSpacing.s18)),
        ],

        // Section Label
        if (totalDisplayCount > 0)
          SliverToBoxAdapter(
            child: Padding(
              padding: const EdgeInsets.fromLTRB(
                AppSpacing.s20,
                0,
                AppSpacing.s20,
                AppSpacing.s12,
              ),
              child: Row(
                mainAxisAlignment: MainAxisAlignment.spaceBetween,
                children: [
                  Text(
                    l10n.artists.toUpperCase(),
                    style: AppFonts.jostStyle(
                      fontSize: 12,
                      fontWeight: FontWeight.w600,
                      letterSpacing: 1.0,
                      color: Colors.white.withValues(alpha: 0.48),
                    ),
                  ),
                  Text(
                    '$totalDisplayCount',
                    style: AppFonts.jostStyle(
                      fontSize: 12,
                      color: Colors.white.withValues(alpha: 0.36),
                    ),
                  ),
                ],
              ),
            ),
          ),

        // Empty Search State
        if (totalDisplayCount == 0)
          SliverFillRemaining(
            hasScrollBody: false,
            child: EmptyStateCard(
              icon: LucideIcons.user,
              title: l10n.noArtistsFound,
            ),
          )
        else if (_listMode)
          // Grouped List Mode (matching Looper's 16px translucent card)
          SliverPadding(
            padding: const EdgeInsets.symmetric(horizontal: AppSpacing.s16),
            sliver: DecoratedSliver(
              decoration: BoxDecoration(
                color: Colors.white.withValues(alpha: 0.055),
                borderRadius: BorderRadius.circular(AppRadius.xl),
                border: Border.all(color: Colors.white.withValues(alpha: 0.04)),
              ),
              sliver: SliverPadding(
                padding: const EdgeInsets.all(AppSpacing.s6),
                sliver: ListWave(
                  child: SliverList.builder(
                    itemCount: totalDisplayCount,
                    itemBuilder: waveItems((context, index) {
                      if (index < displayLocal.length) {
                        final artist = displayLocal[index];
                        final count =
                            songCounts[artist.name.trim().toLowerCase()] ?? 0;
                        return _ArtistListRow(
                          name: artist.name,
                          subtitle: l10n.songsCount(count),
                          isOnline: false,
                          avatar: _LocalArtistAvatar(artist: artist, size: 48),
                          onTap: () => openLocal(artist),
                        );
                      }
                      final online = displayOnline[index - displayLocal.length];
                      return _ArtistListRow(
                        name: online.title,
                        subtitle: online.subtitle ?? 'YouTube Music',
                        isOnline: true,
                        avatar: _OnlineArtistAvatar(
                          url: online.thumbnail,
                          size: 48,
                        ),
                        onTap: () => openOnline(online),
                      );
                    }),
                  ),
                ),
              ),
            ),
          )
        else
          // Redesigned 3-Column Ringed Grid Mode
          SliverPadding(
            padding: const EdgeInsets.symmetric(horizontal: AppSpacing.s18),
            sliver: ListWave(
              child: SliverGrid.builder(
                gridDelegate: const SliverGridDelegateWithMaxCrossAxisExtent(
                  maxCrossAxisExtent: 144,
                  mainAxisSpacing: 18,
                  crossAxisSpacing: 12,
                  childAspectRatio: 0.72,
                ),
                itemCount: totalDisplayCount,
                itemBuilder: waveItems((context, index) {
                  if (index < displayLocal.length) {
                    final artist = displayLocal[index];
                    final count =
                        songCounts[artist.name.trim().toLowerCase()] ?? 0;
                    return _ArtistGridTile(
                      name: artist.name,
                      subtitle: l10n.songsCount(count),
                      isOnline: false,
                      showSourceBadge: showOnline,
                      avatar: _LocalArtistAvatar(artist: artist),
                      onTap: () => openLocal(artist),
                    );
                  }
                  final online = displayOnline[index - displayLocal.length];
                  return _ArtistGridTile(
                    name: online.title,
                    subtitle: online.subtitle ?? 'YouTube Music',
                    isOnline: true,
                    showSourceBadge: true,
                    avatar: _OnlineArtistAvatar(url: online.thumbnail),
                    onTap: () => openOnline(online),
                  );
                }),
              ),
            ),
          ),

        const SliverToBoxAdapter(child: SizedBox(height: 180)),
      ],
    );
  }
}

class _SpotlightArtistCard extends StatelessWidget {
  const _SpotlightArtistCard({
    required this.artist,
    required this.subtitle,
    required this.onTap,
  });

  final Artist artist;
  final String subtitle;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    return Material(
      color: Colors.white.withValues(alpha: 0.055),
      borderRadius: BorderRadius.circular(AppRadius.xl),
      clipBehavior: Clip.antiAlias,
      child: InkWell(
        onTap: onTap,
        child: Container(
          width: 168,
          padding: const EdgeInsets.all(AppSpacing.s10),
          decoration: BoxDecoration(
            borderRadius: BorderRadius.circular(AppRadius.xl),
            border: Border.all(color: Colors.white.withValues(alpha: 0.08)),
          ),
          child: Row(
            children: [
              _LocalArtistAvatar(artist: artist, size: 44),
              const SizedBox(width: AppSpacing.s10),
              Expanded(
                child: Column(
                  mainAxisAlignment: MainAxisAlignment.center,
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      artist.name,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: AppFonts.jostStyle(
                        fontSize: 13.5,
                        fontWeight: FontWeight.w600,
                        color: Colors.white,
                      ),
                    ),
                    const SizedBox(height: AppSpacing.s2),
                    Text(
                      subtitle,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: AppFonts.jostStyle(
                        fontSize: 11.5,
                        color: Colors.white.withValues(alpha: 0.5),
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

class _ArtistGridTile extends StatelessWidget {
  const _ArtistGridTile({
    required this.name,
    required this.subtitle,
    required this.isOnline,
    required this.showSourceBadge,
    required this.avatar,
    required this.onTap,
  });

  final String name;
  final String subtitle;
  final bool isOnline;
  final bool showSourceBadge;
  final Widget avatar;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    return InkWell(
      borderRadius: BorderRadius.circular(AppRadius.xl),
      onTap: onTap,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.center,
        children: [
          AspectRatio(
            aspectRatio: 1.0,
            child: Stack(
              fit: StackFit.expand,
              children: [
                Container(
                  decoration: BoxDecoration(
                    shape: BoxShape.circle,
                    border: Border.all(
                      color: Colors.white.withValues(alpha: 0.14),
                      width: 1.5,
                    ),
                  ),
                  padding: const EdgeInsets.all(AppSpacing.s2),
                  child: avatar,
                ),
                if (showSourceBadge)
                  Positioned(
                    bottom: 2,
                    right: 2,
                    child: Container(
                      width: 24,
                      height: 24,
                      decoration: BoxDecoration(
                        color: const Color(0xFF141418),
                        shape: BoxShape.circle,
                        border: Border.all(
                          color: Colors.white.withValues(alpha: 0.16),
                          width: 1.2,
                        ),
                      ),
                      child: Icon(
                        isOnline ? LucideIcons.cloud : LucideIcons.music,
                        size: 11,
                        color: Colors.white.withValues(alpha: 0.85),
                      ),
                    ),
                  ),
              ],
            ),
          ),
          const SizedBox(height: AppSpacing.s8),
          Text(
            name,
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            textAlign: TextAlign.center,
            style: AppFonts.jostStyle(
              fontWeight: FontWeight.w600,
              fontSize: 13.5,
              color: Colors.white,
            ),
          ),
          const SizedBox(height: AppSpacing.s2),
          Text(
            subtitle,
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            textAlign: TextAlign.center,
            style: AppFonts.jostStyle(
              fontSize: 11.5,
              color: Colors.white.withValues(alpha: 0.5),
            ),
          ),
        ],
      ),
    );
  }
}

class _ArtistListRow extends StatelessWidget {
  const _ArtistListRow({
    required this.name,
    required this.subtitle,
    required this.isOnline,
    required this.avatar,
    required this.onTap,
  });

  final String name;
  final String subtitle;
  final bool isOnline;
  final Widget avatar;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    return InkWell(
      borderRadius: BorderRadius.circular(AppRadius.lg),
      onTap: onTap,
      child: Padding(
        padding: const EdgeInsets.symmetric(
          horizontal: AppSpacing.s10,
          vertical: AppSpacing.s8,
        ),
        child: Row(
          children: [
            avatar,
            const SizedBox(width: AppSpacing.s12),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    name,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: AppFonts.jostStyle(
                      fontSize: 15,
                      fontWeight: FontWeight.w600,
                      color: Colors.white,
                    ),
                  ),
                  const SizedBox(height: 1),
                  Text(
                    subtitle,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: AppFonts.jostStyle(
                      fontSize: 12.5,
                      color: Colors.white.withValues(alpha: 0.5),
                    ),
                  ),
                ],
              ),
            ),
            const SizedBox(width: AppSpacing.s8),
            Container(
              padding: const EdgeInsets.symmetric(
                horizontal: AppSpacing.s8,
                vertical: AppSpacing.s3,
              ),
              decoration: BoxDecoration(
                color: Colors.white.withValues(alpha: 0.08),
                borderRadius: BorderRadius.circular(AppRadius.full),
              ),
              child: Text(
                isOnline ? 'YT' : 'Local',
                style: AppFonts.jostStyle(
                  fontSize: 11,
                  color: Colors.white.withValues(alpha: 0.65),
                ),
              ),
            ),
            const SizedBox(width: AppSpacing.s6),
            Icon(
              LucideIcons.chevronRight,
              size: 16,
              color: Colors.white.withValues(alpha: 0.35),
            ),
          ],
        ),
      ),
    );
  }
}

class _LocalArtistAvatar extends StatelessWidget {
  const _LocalArtistAvatar({required this.artist, this.size});

  final Artist artist;
  final double? size;

  @override
  Widget build(BuildContext context) {
    final isHttp =
        artist.artistImageUrl != null &&
        artist.artistImageUrl!.startsWith('http');
    final child = ClipOval(
      child: OptimizedImage(
        imageUrl: isHttp ? artist.artistImageUrl : null,
        imagePath: isHttp ? null : (artist.artistImageUrl ?? artist.artPath),
        fit: BoxFit.cover,
        placeholder: Container(
          color: Colors.white10,
          child: Center(
            child: Icon(
              LucideIcons.user,
              size: size != null ? size! * 0.45 : 34,
              color: Colors.white38,
            ),
          ),
        ),
      ),
    );
    if (size == null) return child;
    return SizedBox.square(dimension: size, child: child);
  }
}

class _OnlineArtistAvatar extends StatelessWidget {
  const _OnlineArtistAvatar({required this.url, this.size});

  final String? url;
  final double? size;

  @override
  Widget build(BuildContext context) {
    final child = ClipOval(
      child: OptimizedImage(
        imageUrl: url,
        fit: BoxFit.cover,
        placeholder: Container(
          color: Colors.white10,
          child: Center(
            child: Icon(
              LucideIcons.user,
              size: size != null ? size! * 0.45 : 34,
              color: Colors.white38,
            ),
          ),
        ),
      ),
    );
    if (size == null) return child;
    return SizedBox.square(dimension: size, child: child);
  }
}
