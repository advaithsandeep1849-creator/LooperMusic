import 'package:looper_player/core/motion/app_routes.dart';
import 'package:looper_player/core/motion/looper_scroll_physics.dart';
import 'package:looper_player/core/motion/scroll_settler.dart';
import 'package:looper_player/features/online/presentation/online_widgets.dart';
import 'package:looper_player/features/online/presentation/online_providers.dart';
import 'package:looper_player/ui/widgets/sheets/ai_mix_sheet.dart';
import 'package:looper_player/core/providers/collection_navigation.dart';
import 'dart:async';
import 'dart:math' as math;

import 'package:looper_player/core/utils/song_metadata.dart';

import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter/semantics.dart';
import 'package:looper_player/ui/widgets/common/song_artwork.dart';
import 'package:looper_player/ui/widgets/common/mochy_card_row.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_svg/flutter_svg.dart';
import 'package:isar_community/isar.dart';
import 'package:looper_player/core/theme/app_fonts.dart';
import 'package:looper_player/core/theme/app_icons.dart';
import 'package:looper_player/core/services/storage/db_service.dart';
import 'package:looper_player/core/providers/navigation_provider.dart';
import 'package:looper_player/core/utils/responsive.dart';
import 'package:looper_player/features/library/presentation/providers/library/library_notifier.dart';
import 'package:looper_player/features/library/presentation/widgets/songs/songs_list.dart';
import 'package:looper_player/features/playback/presentation/providers/playback/playback_notifier.dart';
import 'package:looper_player/features/playlists/presentation/screens/playlist_view.dart';
import 'package:looper_player/features/settings/presentation/providers/settings_notifier.dart';
import 'package:looper_player/l10n/app_localizations.dart';
import 'package:looper_player/ui/widgets/common/app_refresh_indicator.dart';
import 'package:looper_player/ui/widgets/common/optimized_image.dart';
import 'package:looper_player/ui/widgets/common/selected_avatar.dart';
import 'package:looper_player/ui/widgets/sheets/song_options_bottom_sheet.dart';
import 'package:lucide_icons_flutter/lucide_icons.dart';

import '../../widgets/empty_library_view.dart';
import '../../widgets/library_skeletons.dart';
import '../../widgets/premium_loading_view.dart';
import '../../widgets/premium_section.dart';
import '../library/categories/library_categories_views.dart';
import '../../widgets/genre_card.dart';
import '../../widgets/recent_song_pills.dart';

import 'package:looper_player/core/services/haptics/app_haptics.dart';
import 'package:looper_player/features/settings/domain/home_order.dart';
import 'hold_bloom.dart';
import 'home_hero.dart';
import 'package:looper_player/ui/widgets/common/home_design_kit.dart';

import 'package:looper_player/core/theme/app_tokens.dart';
part 'home_sections.dart';
part 'home_reorder.dart';

class AndroidHomeTab extends ConsumerStatefulWidget {
  const AndroidHomeTab({super.key});

  @override
  ConsumerState<AndroidHomeTab> createState() => _AndroidHomeTabState();
}

class _AndroidHomeTabState extends ConsumerState<AndroidHomeTab>
    with TickerProviderStateMixin {
  // Reorder mode (docs/online/27). Nothing is saved until Done.
  bool _reordering = false;
  List<String> _draftOrder = const [];
  // Set each build: the rows on screen, and whether the 5 s hold may start.
  List<String> _visibleRows = const [];
  bool _holdAllowed = false;

  // The 4 s hold that enters reorder mode: a thin ring fills around the
  // finger from 1 s to 4 s, then ripples spread like a drop on water
  // (see hold_bloom.dart).
  late final _hold = AnimationController(
    vsync: this,
    duration: const Duration(seconds: 3),
  );
  late final _bloom = AnimationController(
    vsync: this,
    duration: const Duration(milliseconds: 1100),
  );
  late final _modeFade = AnimationController(
    vsync: this,
    duration: AppDurations.medium2,
    value: 1,
  );
  Timer? _holdTimer;
  Offset? _holdStart;
  // Where the finger went down, local to Home: the drop's center.
  Offset _dropAt = Offset.zero;
  int _pointers = 0;
  // How far Home is pulled past its top; the hero artwork stretches to fill it.
  final _overscroll = ValueNotifier<double>(0);
  // How far Home is scrolled down (clamped to HomeTopBar.tuckDistance so
  // HomeTopBar stops rebuilding once fully tucked).
  final _scrolled = ValueNotifier<double>(0);

  // Memoized sorted sections so unrelated rebuilds (e.g. playlists, online
  // feed, accent, reorder toggle) don't re-iterate or re-sort the library.
  List<Song>? _cachedSongsForGenres;
  GenreSortOption? _cachedGenreSort;
  String? _cachedUnknownLabel;
  Map<String, List<Song>> _cachedGenresMap = const {};
  List<String> _cachedGenres = const [];

  List<Artist>? _cachedRawArtists;
  List<Song>? _cachedSongsForArtists;
  ArtistSortOption? _cachedArtistSort;
  List<Artist> _cachedArtists = const [];

  List<Album>? _cachedRawAlbums;
  List<Song>? _cachedSongsForAlbums;
  AlbumSortOption? _cachedAlbumSort;
  List<Album> _cachedAlbums = const [];

  // First show: Home waits (briefly) for its small queries, then fades in
  // whole. Without it the hero, Recent and Playlists each popped in a moment
  // after the page and pushed the rows below them down.
  static const _firstShowLimit = Duration(milliseconds: 800);
  bool _shown = false;
  bool _waitedEnough = false;
  Timer? _firstShowTimer;

  @override
  void dispose() {
    _firstShowTimer?.cancel();
    ScrollSettler.setScrolling(false);
    _overscroll.dispose();
    _scrolled.dispose();
    _holdTimer?.cancel();
    if (homeReorderCancel == _cancelReorder) homeReorderCancel = null;
    _hold.dispose();
    _bloom.dispose();
    _modeFade.dispose();
    super.dispose();
  }

  // Both the tab's own route and the route holding the tab navigator must be
  // on top, so a sheet opened by a card's long-press stops the hold.
  bool get _homeOnTop =>
      (ModalRoute.of(context)?.isCurrent ?? true) &&
      (ModalRoute.of(Navigator.of(context).context)?.isCurrent ?? true);

  // Raw pointer events, outside the gesture arena: a card's tap, a scroll
  // or a card's own long-press can win the arena without telling a losing
  // recognizer, which left the old hold running after plain taps. Here any
  // lift, cancel, move past touch slop, second finger or scroll stops it.
  void _onPointerDown(PointerDownEvent e) {
    _pointers++;
    if (_pointers > 1) return _stopHold();
    if (!_bloom.isAnimating) _dropAt = e.localPosition;
    _startHold(e.position);
  }

  void _onPointerMove(PointerMoveEvent e) {
    final start = _holdStart;
    if (start != null && (e.position - start).distance > kTouchSlop) {
      _stopHold();
    }
  }

  void _onPointerEnd(PointerEvent _) {
    _pointers = math.max(0, _pointers - 1);
    _stopHold();
  }

  void _startHold(Offset at) {
    _stopHold();
    if (!_holdAllowed || _bloom.isAnimating) return;
    _holdStart = at;
    var seconds = 0;
    _holdTimer = Timer.periodic(const Duration(seconds: 1), (_) {
      seconds++;
      if (!mounted || !_holdAllowed || !_homeOnTop) return _stopHold();
      if (seconds == 1) {
        _hold.forward(from: 0);
      } else if (seconds < 4) {
        AppHaptics.tick();
      } else {
        _enterReorder();
      }
    });
  }

  void _stopHold() {
    _holdTimer?.cancel();
    _holdTimer = null;
    _holdStart = null;
    if (_bloom.isAnimating) return;
    // Stop first: a grow that just started still reads 0.
    _hold.stop();
    if (_hold.value > 0) {
      _hold.animateBack(
        0,
        duration: AppDurations.medium1,
        curve: AppCurves.standard,
      );
    }
  }

  void _enterReorder() {
    _holdTimer?.cancel();
    _holdTimer = null;
    _holdStart = null;
    AppHaptics.success();
    void swapIn() {
      if (!mounted || _reordering) return;
      setState(() {
        _reordering = true;
        _draftOrder = [..._visibleRows];
      });
      _modeFade.forward(from: 0);
      homeReorderCancel = _cancelReorder;
    }

    if (MediaQuery.disableAnimationsOf(context)) {
      _hold.value = 0;
      return swapIn();
    }
    // Reorder mode fades in under the ripples, just after the splash.
    void onBloom() {
      if (_bloom.value < 0.12) return;
      _bloom.removeListener(onBloom);
      swapIn();
    }

    _bloom.addListener(onBloom);
    _bloom.forward(from: 0).whenComplete(() {
      _bloom.removeListener(onBloom);
      if (!mounted) return;
      swapIn();
      _hold.value = 0;
      _bloom.value = 0;
    });
  }

  void _cancelReorder() => _leaveReorder(save: false);

  /// [to] is the index before removal, as [SliverReorderableList] gives it.
  void _moveDraft(List<String> rows, int from, int to) {
    if (to > from) to--;
    setState(() => _draftOrder = rows..insert(to, rows.removeAt(from)));
  }

  void _leaveReorder({required bool save}) {
    if (!_reordering) return;
    if (save) {
      final saved = ref.read(settingsProvider).homeSectionOrder;
      ref
          .read(settingsProvider.notifier)
          .updateHomeSectionOrder(mergeHomeOrder(saved, _draftOrder));
      AppHaptics.success();
    }
    homeReorderCancel = null;
    setState(() => _reordering = false);
    _modeFade.forward(from: 0);
  }

  void _showSongOptions(BuildContext context, Song song) {
    showSongOptionsBottomSheet(
      context: context,
      ref: ref,
      song: song,
      showEqualizerAndTechnicalInfoOptions: false,
    );
  }

  @override
  Widget build(BuildContext context) {
    final showAlbumInQuickPicks = watchShowAlbumInQuickPicks(ref);
    // This tab is now permanently mounted alongside Songs/Library (see
    // AndroidMainScreen) instead of being torn down on every tab switch, so
    // an unscoped watch of the entire LibraryState/AppSettings objects meant
    // it silently rebuilt this whole (large, image-heavy) tab in the
    // background on every unrelated settings tweak or library write - e.g.
    // every darkness slider drag, or the ~20s listen-time checkpoint during
    // any playback - even while a different tab was on screen. Select just
    // the fields this tab actually renders.
    final (
      songs,
      rawArtists,
      rawAlbums,
      isInitialized,
      isScanning,
      previewReady,
      previewQuickPicks,
      previewRecentlyAdded,
    ) = ref.watch(
      libraryProvider.select(
        (s) => (
          s.songs,
          s.artists,
          s.albums,
          s.isInitialized,
          s.isScanning,
          s.previewReady,
          s.previewQuickPicks,
          s.previewRecentlyAdded,
        ),
      ),
    );
    // App start, saved library still loading: Quick Picks and Recently
    // Added come from small queries of their own, and every other section
    // shows a skeleton until its data is in.
    final bool loadingInParts = !isInitialized && previewReady;
    final l10n = AppLocalizations.of(context)!;
    final (
      albumSortOptionIndex,
      artistSortOptionIndex,
      genreSortOptionIndex,
      disableBlur,
      enableDynamicTheming,
      homeSectionOrder,
      showHomeArtists,
      showHomeAlbums,
      showHomeGenres,
      showHomeRecent,
      showHomePlaylists,
    ) = ref.watch(
      settingsProvider.select(
        (s) => (
          s.albumSortOptionIndex,
          s.artistSortOptionIndex,
          s.genreSortOptionIndex,
          s.disableBlur,
          s.enableDynamicTheming,
          s.homeSectionOrder,
          s.showHomeArtists,
          s.showHomeAlbums,
          s.showHomeGenres,
          s.showHomeRecent,
          s.showHomePlaylists ?? true,
        ),
      ),
    );
    final recentAsync = ref.watch(dashboardRecentlyPlayedProvider);
    final playlistsAsync = ref.watch(dashboardPlaylistsProvider);
    final recentSongs = recentAsync.value ?? [];
    final playlists = playlistsAsync.value ?? [];

    final albumSort =
        AlbumSortOption.values[albumSortOptionIndex.clamp(
          0,
          AlbumSortOption.values.length - 1,
        )];
    final artistSort =
        ArtistSortOption.values[artistSortOptionIndex.clamp(
          0,
          ArtistSortOption.values.length - 1,
        )];
    final genreSort =
        GenreSortOption.values[genreSortOptionIndex.clamp(
          0,
          GenreSortOption.values.length - 1,
        )];

    Map<String, List<Song>> genresMap = const {};
    List<String> genres = const [];
    if (showHomeGenres) {
      if (!identical(_cachedSongsForGenres, songs) ||
          _cachedGenreSort != genreSort ||
          _cachedUnknownLabel != l10n.unknown) {
        final map = <String, List<Song>>{};
        for (var song in songs) {
          final genre = song.genre ?? l10n.unknown;
          map.putIfAbsent(genre, () => []).add(song);
        }
        final list = map.keys.toList();
        sortGenresList(list, map, genreSort);
        _cachedSongsForGenres = songs;
        _cachedGenreSort = genreSort;
        _cachedUnknownLabel = l10n.unknown;
        _cachedGenresMap = map;
        _cachedGenres = list;
      }
      genresMap = _cachedGenresMap;
      genres = _cachedGenres;
    }

    List<Artist> artists = const [];
    if (showHomeArtists) {
      if (!identical(_cachedRawArtists, rawArtists) ||
          !identical(_cachedSongsForArtists, songs) ||
          _cachedArtistSort != artistSort) {
        final list = List<Artist>.from(rawArtists);
        sortArtistsList(list, songs, artistSort);
        _cachedRawArtists = rawArtists;
        _cachedSongsForArtists = songs;
        _cachedArtistSort = artistSort;
        _cachedArtists = list;
      }
      artists = _cachedArtists;
    }

    List<Album> albums = const [];
    if (showHomeAlbums) {
      if (!identical(_cachedRawAlbums, rawAlbums) ||
          !identical(_cachedSongsForAlbums, songs) ||
          _cachedAlbumSort != albumSort) {
        final list = List<Album>.from(rawAlbums);
        sortAlbumsList(list, songs, albumSort);
        _cachedRawAlbums = rawAlbums;
        _cachedSongsForAlbums = songs;
        _cachedAlbumSort = albumSort;
        _cachedAlbums = list;
      }
      albums = _cachedAlbums;
    }

    // Reopening the app: the saved library is still loading from the
    // database - show the layout it's about to fill.
    if (!isInitialized && !previewReady) {
      return const LoadStateSwitcher(state: 'loading', child: HomeSkeleton());
    }

    // First scan of an empty library can take minutes; keep the animated
    // view with its rotating progress messages for that.
    if (isScanning && songs.isEmpty) {
      return const LoadStateSwitcher(
        state: 'scanning',
        child: PremiumLoadingView(),
      );
    }

    if (songs.isEmpty && !loadingInParts && !ref.watch(onlineActiveProvider)) {
      return LoadStateSwitcher(
        state: 'empty',
        child: SafeArea(child: EmptyLibraryView(title: l10n.noSongsFound)),
      );
    }

    // Quick Picks (most played, up to 18 for 3 pages of 6) and Recently
    // Added (newest first) are computed in memoized providers instead of
    // inline here - same sort, same output, just not redone on every
    // rebuild of this screen. See their doc comments in library_notifier.dart.
    final allQuickPicks = ref.watch(homeQuickPicksMixedProvider);
    final dateAddedSongs = ref.watch(homeRecentlyAddedProvider);

    // Same rule as sheets: Dynamic Theming's blur toggle, else
    // "Always Blur Sheets".
    final useBlur = ref.watch(
      settingsProvider.select((s) => s.sheetShouldBlur),
    );
    final statusBarBlur = ref.watch(
      settingsProvider.select((s) => s.statusBarBlur),
    );

    final onlineActive = ref.watch(onlineActiveProvider);
    // Online rows count as shown only with content, like on screen.
    final (onlineFirstLoad, hasOnlineMore) = onlineActive
        ? ref.watch(
            onlineHomeProvider.select(
              (h) => (h.loading && h.shelves.isEmpty, h.shelves.length > 2),
            ),
          )
        : (false, false);
    final hasOnlineArtists =
        onlineActive &&
        ref.watch(
          onlineArtistsForYouProvider.select(
            (a) => a.value?.isNotEmpty ?? false,
          ),
        );

    // Switching tabs cancels reorder mode.
    ref.listen(appNavigationProvider.select((s) => s.activeItem), (_, item) {
      if (item != NavItem.home) _cancelReorder();
    });

    // Online mode: the hero is all online (For you, home shelves, your
    // online plays); the device library only as an offline/empty fallback.
    final heroOnlineAsync = onlineActive
        ? ref.watch(homeHeroOnlineProvider)
        : null;
    final heroOnline = heroOnlineAsync?.value;
    if (!_shown) {
      bool pending(AsyncValue<Object?>? v) =>
          v != null && !v.hasValue && !v.hasError;
      if (!_waitedEnough &&
          (pending(recentAsync) ||
              pending(playlistsAsync) ||
              pending(heroOnlineAsync))) {
        _firstShowTimer ??= Timer(_firstShowLimit, () {
          if (mounted) setState(() => _waitedEnough = true);
        });
        return const LoadStateSwitcher(state: 'loading', child: HomeSkeleton());
      }
      _firstShowTimer?.cancel();
      _shown = true;
    }
    final useOnlineHero = heroOnline != null && heroOnline.mix.isNotEmpty;
    // While homeHeroOnlineProvider queries playEvents on launch, keep showing
    // the already-loaded online quick picks instead of flashing the local
    // device library; only fall back to local when online failed or is empty.
    final hasCachedOnline =
        onlineActive &&
        ref.watch(
          onlineHomeProvider.select(
            (h) => h.forYou.isNotEmpty || h.shelves.isNotEmpty,
          ),
        );
    final heroWaits =
        onlineActive &&
        !useOnlineHero &&
        (onlineFirstLoad || (heroOnlineAsync?.isLoading ?? false));
    final heroMix = useOnlineHero
        ? heroOnline.mix
        : (heroWaits && !hasCachedOnline ? const <Song>[] : allQuickPicks);
    final heroLibrary = useOnlineHero
        ? heroOnline.pool
        : (heroWaits
              ? (hasCachedOnline ? allQuickPicks : const <Song>[])
              : songs);

    final header = HomeHero(
      key: const ValueKey('header'),
      mix: heroMix,
      library: heroLibrary,
      artists: rawArtists,
      stretch: _overscroll,
      onPlayMix: () {
        AppHaptics.medium();
        ref
            .read(playbackProvider.notifier)
            .setPlaylist(List<Song>.from(heroMix)..shuffle());
      },
      onPlayCover: (queue, index) {
        AppHaptics.light();
        ref
            .read(playbackProvider.notifier)
            .setPlaylist(queue, initialIndex: index);
      },
      onSurprise: (pick) {
        AppHaptics.medium();
        final queue = List<Song>.from(heroLibrary)..shuffle();
        if (pick != null) {
          queue
            ..removeWhere((s) => s.path == pick.path)
            ..insert(0, pick);
        }
        ref.read(playbackProvider.notifier).setPlaylist(queue);
      },
      onOpenAiMix: () {
        AppHaptics.medium();
        showAiMixSheet(context);
      },
    );

    // Every row follows homeSectionOrder. Rows with nothing to show keep
    // their slot but are left out, also in reorder mode.
    final visibleRows = <String>[];
    final rowSlivers = <Widget>[];
    for (final section in homeSectionOrder) {
      final slivers = <Widget>[];
      if (section == 'quick_picks') {
        if (allQuickPicks.isNotEmpty) {
          slivers.add(
            SliverToBoxAdapter(
              child: HomeSectionHeader(
                label: l10n.homePicksLabel,
                title: l10n.homeForYou,
                // Right under the hero when it is the first row.
                padding: EdgeInsets.fromLTRB(
                  AppSpacing.s23,
                  visibleRows.isEmpty ? 0 : AppSpacing.s36,
                  AppSpacing.s16,
                  AppSpacing.s19,
                ),
                trailing: HomeRoundButton(
                  semanticLabel: l10n.playAll,
                  onTap: () {
                    AppHaptics.medium();
                    ref
                        .read(playbackProvider.notifier)
                        .setPlaylist(allQuickPicks);
                  },
                  child: homeSectionPlayIcon,
                ),
              ),
            ),
          );
          slivers.add(
            SliverToBoxAdapter(
              child: _buildPicksPager(
                allQuickPicks,
                l10n,
                showAlbum: showAlbumInQuickPicks,
              ),
            ),
          );
        }
      } else if (section == 'online_feed') {
        if (onlineActive) slivers.add(const OnlineFeedSliver());
      } else if (section == 'online_artists') {
        // Mood chips sit just above Artists for you (they hide themselves
        // when there are no moods).
        if (onlineActive) slivers.add(const OnlineMoodChipsSliver());
        if (onlineActive && (hasOnlineArtists || onlineFirstLoad)) {
          slivers.add(const OnlineArtistsSliver());
        }
      } else if (section == 'online_more') {
        if (onlineActive && (hasOnlineMore || onlineFirstLoad)) {
          slivers.add(const OnlineMoreSliver());
        }
      } else if (section == 'songs' && dateAddedSongs.isNotEmpty) {
        slivers.add(
          SliverToBoxAdapter(
            child: _homeSectionHeader(
              title: l10n.songs,
              onViewAll: () {
                AppHaptics.light();
                ref.read(appNavigationProvider.notifier).setItem(NavItem.songs);
              },
            ),
          ),
        );

        slivers.add(
          SliverList(
            delegate: SliverChildBuilderDelegate(
              (context, index) {
                final song = dateAddedSongs[index];
                return SongTile(
                  showAlbum: true,
                  key: ValueKey(song.path),
                  song: song,
                  l10n: l10n,
                  songs: dateAddedSongs,
                  // Only the first rows are loaded yet; a tap queues the
                  // whole Recently Added list once it is in.
                  resolveQueue: loadingInParts
                      ? () async {
                          await ref
                              .read(libraryProvider.notifier)
                              .loadedSongs();
                          return ref.read(homeRecentlyAddedProvider);
                        }
                      : null,
                );
              },
              childCount: dateAddedSongs.length > 10
                  ? 10
                  : dateAddedSongs.length,
            ),
          ),
        );
        slivers.add(
          const SliverToBoxAdapter(child: SizedBox(height: AppSpacing.s16)),
        );
      } else if (section == 'playlists') {
        if (showHomePlaylists && (playlists.isNotEmpty || loadingInParts)) {
          final displayCount = math.min(15, playlists.length);
          final hasMore = playlists.length > 15;
          slivers.add(
            _buildHorizontalSection(
              title: l10n.library,
              snapExtent: 145,
              label: l10n.homeYourOwn,
              actionText: l10n.viewAll,
              onActionTap: () {
                AppHaptics.medium();
                ref
                    .read(appNavigationProvider.notifier)
                    .setItem(NavItem.playlists);
              },
              itemCount: (loadingInParts && playlists.isEmpty)
                  ? 0
                  : displayCount + (hasMore ? 1 : 0),
              loading: loadingInParts && playlists.isEmpty,
              itemBuilder: (context, index) {
                if (index >= displayCount) {
                  return _buildViewAllEndCard(
                    onTap: () => ref
                        .read(appNavigationProvider.notifier)
                        .setItem(NavItem.playlists),
                    l10n: l10n,
                    width: 128,
                  );
                }
                return Padding(
                  padding: const EdgeInsets.symmetric(horizontal: 8.5),
                  child: SizedBox(
                    width: 128,
                    child: PlaylistCard(
                      playlist: playlists[index],
                      titleStyle: homeCardTitle(),
                      subtitleStyle: homeCardSub(size: 15),
                    ),
                  ),
                );
              },
            ),
          );
        }
      } else if (section == 'artists') {
        if (showHomeArtists && (artists.isNotEmpty || loadingInParts)) {
          final displayCount = math.min(15, artists.length);
          final hasMore = artists.length > 15;
          slivers.add(
            _buildHorizontalSection(
              title: l10n.artists,
              snapExtent: 98,
              actionText: l10n.viewAll,
              onActionTap: () {
                AppHaptics.medium();
                ref
                    .read(appNavigationProvider.notifier)
                    .setItem(NavItem.artists);
              },
              itemCount: (loadingInParts && artists.isEmpty)
                  ? 0
                  : displayCount + (hasMore ? 1 : 0),
              loading: loadingInParts && artists.isEmpty,
              circleSkeleton: true,
              arrows: true,
              itemBuilder: (context, index) {
                if (index >= displayCount) {
                  return _buildViewAllEndCard(
                    onTap: () => ref
                        .read(appNavigationProvider.notifier)
                        .setItem(NavItem.artists),
                    l10n: l10n,
                    width: 90,
                    circle: true,
                  );
                }
                return _buildArtistItem(artists[index], l10n);
              },
              listHeight: 108,
            ),
          );
        }
      } else if (section == 'albums') {
        if (showHomeAlbums && (albums.isNotEmpty || loadingInParts)) {
          final displayCount = math.min(15, albums.length);
          final hasMore = albums.length > 15;
          slivers.add(
            _buildHorizontalSection(
              title: l10n.albums,
              snapExtent: 145,
              actionText: l10n.viewAll,
              onActionTap: () {
                AppHaptics.medium();
                ref
                    .read(appNavigationProvider.notifier)
                    .setItem(NavItem.albums);
              },
              itemCount: (loadingInParts && albums.isEmpty)
                  ? 0
                  : displayCount + (hasMore ? 1 : 0),
              loading: loadingInParts && albums.isEmpty,
              itemBuilder: (context, index) {
                if (index >= displayCount) {
                  return _buildViewAllEndCard(
                    onTap: () => ref
                        .read(appNavigationProvider.notifier)
                        .setItem(NavItem.albums),
                    l10n: l10n,
                    width: 128,
                  );
                }
                return _buildAlbumItem(albums[index], l10n);
              },
              listHeight: 190,
            ),
          );
        }
      } else if (section == 'genres') {
        // Genres are counted over every song, so they wait for all of them.
        if (showHomeGenres && (genres.isNotEmpty || loadingInParts)) {
          final displayCount = math.min(15, genres.length);
          final hasMore = genres.length > 15;
          slivers.add(
            _buildHorizontalSection(
              title: l10n.genres,
              snapExtent: _HomeTabSections._genreCardWidth + 12,
              actionText: l10n.viewAll,
              onActionTap: () {
                AppHaptics.medium();
                ref
                    .read(appNavigationProvider.notifier)
                    .setItem(NavItem.genres);
              },
              itemCount: (loadingInParts && genres.isEmpty)
                  ? 0
                  : displayCount + (hasMore ? 1 : 0),
              listHeight: _HomeTabSections.genreRowHeight,
              loading: loadingInParts && genres.isEmpty,
              itemBuilder: (context, index) {
                if (index >= displayCount) {
                  return _buildViewAllEndCard(
                    onTap: () => ref
                        .read(appNavigationProvider.notifier)
                        .setItem(NavItem.genres),
                    l10n: l10n,
                    width: _HomeTabSections._genreCardWidth,
                  );
                }
                final genre = genres[index];
                return _buildGenreItem(genre, genresMap[genre]!);
              },
            ),
          );
        }
      } else if (section == 'recent') {
        if (showHomeRecent && recentSongs.isNotEmpty) {
          slivers.add(
            SliverToBoxAdapter(
              child: _homeSectionHeader(
                title: l10n.recentPlayed,
                onViewAll: () {
                  AppHaptics.light();
                  ref
                      .read(appNavigationProvider.notifier)
                      .setItem(NavItem.history);
                },
              ),
            ),
          );

          slivers.add(
            SliverToBoxAdapter(
              child: RecentSongPills(songs: recentSongs, horizontalPadding: 16),
            ),
          );
          slivers.add(
            const SliverToBoxAdapter(child: SizedBox(height: AppSpacing.s16)),
          );
        }
      }
      if (slivers.isNotEmpty) {
        visibleRows.add(section);
        rowSlivers.addAll(slivers);
      }
    }
    _visibleRows = visibleRows;
    _holdAllowed =
        !_reordering &&
        !loadingInParts &&
        !onlineFirstLoad &&
        visibleRows.length >= 2;

    final accent = ref.watch(settingsProvider.select((s) => s.accent));
    final orderedSlivers = <Widget>[
      SliverToBoxAdapter(
        child: RepaintBoundary(
          child: AnimatedSwitcher(
            duration: AppDurations.short4,
            transitionBuilder: frozenFadeTransition,
            child: _reordering
                ? Padding(
                    padding: EdgeInsets.only(
                      top: MediaQuery.paddingOf(context).top,
                    ),
                    child: _buildReorderBar(l10n, useBlur, accent),
                  )
                : header,
          ),
        ),
      ),
      SliverFadeTransition(
        opacity: CurvedAnimation(parent: _modeFade, curve: AppCurves.standard),
        sliver: _reordering
            ? _buildReorderList(
                l10n: l10n,
                accent: accent,
                visible: visibleRows,
                allQuickPicks: allQuickPicks,
                dateAddedSongs: dateAddedSongs,
                recentSongs: recentSongs,
                albums: albums,
                artists: artists,
                genres: genres,
                genresMap: genresMap,
              )
            : rowSlivers.isEmpty
            ? const SliverToBoxAdapter(child: SizedBox.shrink())
            : SliverMainAxisGroup(slivers: rowSlivers),
      ),
    ];

    if (!onlineActive && !_reordering) {
      orderedSlivers.add(
        const SliverToBoxAdapter(child: OnlineDisabledHomeFooter()),
      );
    }

    orderedSlivers.add(const SliverToBoxAdapter(child: SizedBox(height: 200)));

    return LoadStateSwitcher(
      state: 'content',
      child: SafeArea(
        top: false,
        child: _wrapHold(
          accent: accent,
          child: AppRefreshIndicator(
            enabled: !_reordering,
            onRefresh: () async {
              final futures = <Future>[];
              if (ref.read(onlineActiveProvider)) {
                futures.add(
                  ref
                      .read(onlineHomeProvider.notifier)
                      .load(force: true)
                      .timeout(const Duration(seconds: 15))
                      .catchError((e) {
                        if (context.mounted) {
                          ScaffoldMessenger.of(context).showSnackBar(
                            SnackBar(
                              content: Text(
                                AppLocalizations.of(context)!.onlineLoadFailed,
                              ),
                            ),
                          );
                        }
                      }),
                );
              }
              ref
                  .read(libraryProvider.notifier)
                  .refreshLibrary(showVisualIndicator: true)
                  .ignore();

              if (futures.isNotEmpty) {
                await Future.wait(futures);
              }
            },
            child: Stack(
              children: [
                NotificationListener<ScrollNotification>(
                  onNotification: (n) {
                    if (n.depth == 0) {
                      if (n is ScrollStartNotification) {
                        ScrollSettler.setScrolling(true);
                      } else if (n is ScrollEndNotification) {
                        ScrollSettler.setScrolling(false);
                      }
                      if (n is ScrollUpdateNotification) {
                        final m = n.metrics;
                        _overscroll.value = math.max(
                          0.0,
                          m.minScrollExtent - m.pixels,
                        );
                        _scrolled.value = (m.pixels - m.minScrollExtent).clamp(
                          0.0,
                          HomeTopBar.tuckDistance,
                        );
                      }
                    }
                    return false;
                  },
                  child: CustomScrollView(
                    physics: const AlwaysScrollableScrollPhysics(
                      parent: LooperScrollPhysics(),
                    ),
                    slivers: orderedSlivers,
                  ),
                ),
                // Pinned over the page; the reorder bar takes its place.
                if (!_reordering)
                  HomeTopBar(
                    blur: statusBarBlur,
                    scrolled: _scrolled,
                    onProfile: () {
                      AppHaptics.light();
                      ref
                          .read(appNavigationProvider.notifier)
                          .setItem(NavItem.account);
                    },
                  ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}
