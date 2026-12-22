import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:looper_player/core/motion/app_routes.dart';
import 'package:looper_player/core/utils/motion.dart';
import 'package:looper_player/core/motion/looper_scroll_physics.dart';
import 'package:looper_player/core/services/haptics/app_haptics.dart';
import 'package:looper_player/core/services/haptics/haptic_snack_bar.dart';
import 'package:looper_player/core/theme/app_fonts.dart';
import 'package:looper_player/core/utils/logger_helper.dart';
import 'package:looper_player/features/online/data/online_api.dart';
import 'package:looper_player/features/online/data/recommendation_engine.dart';
import 'package:looper_player/features/online/data/ytm_activity.dart';
import 'package:looper_player/features/library/domain/models/models.dart';
import 'package:looper_player/features/library/presentation/widgets/songs/song_tile.dart';
import 'package:looper_player/features/playlists/data/services/playlist_service.dart';
import 'package:looper_player/ui/widgets/common/queue_toggle.dart';
import 'package:looper_player/ui/widgets/common/home_design_kit.dart';
import 'package:looper_player/ui/widgets/sheets/app_bottom_sheet.dart';
import 'package:looper_player/ui/widgets/sheets/song_options_bottom_sheet.dart';
import 'package:looper_player/ui/widgets/sheets/add_to_playlist_sheet.dart';
import 'package:looper_player/features/online/data/parsers.dart';
import 'package:looper_player/features/online/data/taste_store.dart';
import 'package:looper_player/features/online/presentation/online_providers.dart';
import 'package:looper_player/features/online/presentation/online_view_all_screen.dart';
import 'package:looper_player/features/online/presentation/online_widgets.dart';
import 'package:looper_player/ui/widgets/common/optimized_image.dart';
import 'package:looper_player/features/playback/presentation/providers/playback/playback_notifier.dart';
import 'package:looper_player/l10n/app_localizations.dart';
import 'package:looper_player/ui/widgets/collection_detail/collection_hero.dart';
import 'package:lucide_icons_flutter/lucide_icons.dart';

import 'package:looper_player/core/theme/app_tokens.dart';

/// An online album, playlist or artist: header, play/shuffle, the song
/// list, and (for artists) the carousels below it.
class OnlineCollectionScreen extends ConsumerStatefulWidget {
  const OnlineCollectionScreen({super.key, required this.collection});
  final OnlineCollection collection;

  @override
  ConsumerState<OnlineCollectionScreen> createState() =>
      _OnlineCollectionScreenState();
}

class _OnlineCollectionScreenState
    extends ConsumerState<OnlineCollectionScreen> {
  late final ScrollController _controller = ScrollController();
  final List<OnlineSong> _addedSongs = [];
  final Set<String> _removedVideoIds = {};
  String? _titleOverride;
  Future<List<OnlineSong>>? _suggestionsFuture;
  String? _suggestionsKey;

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  Future<void> _renameYouTubePlaylist(String playlistId, String current) async {
    final l10n = AppLocalizations.of(context)!;
    final controller = TextEditingController(text: current)
      ..selection = TextSelection(baseOffset: 0, extentOffset: current.length);
    final next = await showTaskDialog<String>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        backgroundColor: Theme.of(dialogContext).colorScheme.surfaceContainer,
        title: Text(l10n.renamePlaylist),
        content: TextField(
          controller: controller,
          autofocus: true,
          decoration: InputDecoration(hintText: l10n.playlistNameHint),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(dialogContext),
            child: Text(l10n.cancel),
          ),
          TextButton(
            onPressed: () {
              final t = controller.text.trim();
              if (t.isNotEmpty) Navigator.pop(dialogContext, t);
            },
            child: Text(l10n.save),
          ),
        ],
      ),
    ).whenComplete(controller.dispose);
    if (next == null || !mounted) return;
    final ok = await YtmActivity.renamePlaylist(playlistId, next);
    if (!mounted) return;
    if (ok) {
      setState(() => _titleOverride = next);
      ref.invalidate(onlinePageProvider(widget.collection.browseId));
    } else {
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text(l10n.ytPlaylistEditFailed),
          behavior: SnackBarBehavior.floating,
        ),
      );
    }
  }

  Future<void> _deleteYouTubePlaylist(String playlistId, String title) async {
    final l10n = AppLocalizations.of(context)!;
    final confirmed = await showTaskDialog<bool>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        backgroundColor: Theme.of(dialogContext).colorScheme.surfaceContainer,
        title: Text(l10n.deletePlaylist),
        content: Text(l10n.deletePlaylistConfirm(title)),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(dialogContext, false),
            child: Text(l10n.cancel),
          ),
          TextButton(
            onPressed: () => Navigator.pop(dialogContext, true),
            style: TextButton.styleFrom(foregroundColor: Colors.redAccent),
            child: Text(l10n.delete),
          ),
        ],
      ),
    );
    if (confirmed != true || !mounted) return;
    final ok = await YtmActivity.deletePlaylist(playlistId);
    if (!mounted) return;
    if (ok) {
      Navigator.of(context).maybePop();
    } else {
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text(l10n.ytPlaylistEditFailed),
          behavior: SnackBarBehavior.floating,
        ),
      );
    }
  }

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context)!;
    final isGenre = widget.collection.browseId.startsWith('genre:');
    final page = isGenre
        ? ref.watch(onlineGenrePageProvider(widget.collection.title))
        : ref.watch(onlinePageProvider(widget.collection.browseId));
    final isArtist =
        widget.collection.kind == CollectionKind.artist ||
        widget.collection.browseId.startsWith('UC') ||
        widget.collection.subtitle?.toLowerCase().contains('subscriber') ==
            true;

    return Scaffold(
      backgroundColor: Theme.of(context).colorScheme.surface,
      // The hero runs under the status bar; loading / error keep the inset.
      body: SafeArea(
        // Per state below, so the outgoing spinner keeps its inset.
        top: false,
        // Spinner -> page crossfades instead of the hero popping in on one
        // frame. Stack expands so each state keeps the full body size.
        child: AnimatedSwitcher(
          duration: Motion.reducedOf(context)
              ? AppDurations.short2
              : AppDurations.short4,
          switchInCurve: AppCurves.emphasized,
          switchOutCurve: AppCurves.emphasized,
          layoutBuilder: (current, previous) =>
              Stack(fit: StackFit.expand, children: [...previous, ?current]),
          child: KeyedSubtree(
            key: ValueKey(
              page.hasValue ? 'data' : (page.hasError ? 'error' : 'loading'),
            ),
            child: SafeArea(
              top: !page.hasValue,
              bottom: false,
              child: page.when(
                loading: () => Column(
                  children: [
                    // Same button and spot as CollectionHeroBar once loaded.
                    Padding(
                      padding: const EdgeInsets.fromLTRB(
                        AppSpacing.s20,
                        AppSpacing.s8,
                        AppSpacing.s20,
                        AppSpacing.s8,
                      ),
                      child: SizedBox(
                        height: 48,
                        child: Align(
                          alignment: Alignment.centerLeft,
                          child: HeroRoundButton(
                            icon: LucideIcons.arrowLeft,
                            size: 40,
                            onTap: () => Navigator.of(context).maybePop(),
                          ),
                        ),
                      ),
                    ),
                    const Expanded(
                      child: Center(child: CircularProgressIndicator()),
                    ),
                  ],
                ),
                error: (e, _) => Column(
                  children: [
                    // Same button and spot as CollectionHeroBar once loaded.
                    Padding(
                      padding: const EdgeInsets.fromLTRB(
                        AppSpacing.s20,
                        AppSpacing.s8,
                        AppSpacing.s20,
                        AppSpacing.s8,
                      ),
                      child: SizedBox(
                        height: 48,
                        child: Align(
                          alignment: Alignment.centerLeft,
                          child: HeroRoundButton(
                            icon: LucideIcons.arrowLeft,
                            size: 40,
                            onTap: () => Navigator.of(context).maybePop(),
                          ),
                        ),
                      ),
                    ),
                    Expanded(
                      child: Center(
                        child: Column(
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            Text(
                              l10n.onlineLoadFailed,
                              textAlign: TextAlign.center,
                              style: AppFonts.jostStyle(color: Colors.white70),
                            ),
                            TextButton(
                              onPressed: () => isGenre
                                  ? ref.invalidate(
                                      onlineGenrePageProvider(
                                        widget.collection.title,
                                      ),
                                    )
                                  : ref.invalidate(
                                      onlinePageProvider(
                                        widget.collection.browseId,
                                      ),
                                    ),
                              child: Text(l10n.retry),
                            ),
                          ],
                        ),
                      ),
                    ),
                  ],
                ),
                data: (p) {
                  final visibleOnline = [
                    for (final s in p.songs)
                      if (!_removedVideoIds.contains(s.videoId)) s,
                    for (final s in _addedSongs)
                      if (!_removedVideoIds.contains(s.videoId) &&
                          !p.songs.any((x) => x.videoId == s.videoId))
                        s,
                  ];
                  final songs = [for (final s in visibleOnline) s.toSong()];
                  final art = p.thumbnail ?? widget.collection.thumbnail;
                  final title =
                      _titleOverride ??
                      (p.title.isEmpty ? widget.collection.title : p.title);
                  final subtitle = p.subtitle ?? widget.collection.subtitle;
                  final isConnected = ref.watch(isOnlineConnectedProvider);
                  final isPlaylist =
                      !isArtist &&
                      widget.collection.kind == CollectionKind.playlist &&
                      !widget.collection.isRadio;
                  final playlistId =
                      p.playlistId ??
                      widget.collection.playlistId ??
                      (widget.collection.browseId.startsWith('VL')
                          ? widget.collection.browseId.substring(2)
                          : null);
                  final isOwnedPlaylist =
                      isPlaylist &&
                      isConnected &&
                      (p.isOwned || widget.collection.isOwned);
                  final canSaveCollection =
                      !isArtist &&
                      isConnected &&
                      !isOwnedPlaylist &&
                      playlistId != null &&
                      playlistId.isNotEmpty &&
                      playlistId != 'LM' &&
                      !playlistId.startsWith('RD');

                  if (isPlaylist && !isGenre) {
                    final key =
                        '${widget.collection.browseId}:${p.songs.length}';
                    if (_suggestionsKey != key) {
                      _suggestionsKey = key;
                      _suggestionsFuture =
                          RecommendationEngine.playlistSuggestions(
                            playlistId: playlistId,
                            existingSongs: visibleOnline,
                          );
                    }
                  }

                  final totalMs = songs.fold<int>(
                    0,
                    (a, s) => a + (s.duration ?? 0),
                  );
                  final meta = [
                    if (songs.isNotEmpty) l10n.songsCount(songs.length),
                    if (totalMs >= 60000) l10n.minutesShort(totalMs ~/ 60000),
                  ].join(' \u2022 ');
                  // Artists show their audience ("239M monthly audience").
                  final metaLine = isArtist && subtitle != null
                      ? subtitle
                      : meta.isNotEmpty
                      ? meta
                      : (subtitle ?? '');
                  void play({bool shuffle = false}) {
                    AppHaptics.light();
                    ref
                        .read(playbackProvider.notifier)
                        .playCollection(songs, shuffle: shuffle);
                  }

                  Widget follow({double height = 48}) => _FollowButton(
                    collection: widget.collection,
                    title: title,
                    thumbnail: art,
                    channelId: p.channelId,
                    initialSubscribed: p.isSubscribed,
                    height: height,
                  );

                  Widget saveButton({double height = 48}) =>
                      _SaveCollectionButton(
                        collection: widget.collection,
                        playlistId: playlistId!,
                        initialSaved: p.isSaved,
                        height: height,
                      );

                  return Stack(
                    children: [
                      CustomScrollView(
                        controller: _controller,
                        physics: const LooperScrollPhysics(),
                        slivers: [
                          SliverToBoxAdapter(
                            child: CollectionHero(
                              isArtist: isArtist,
                              title: title,
                              meta: metaLine,
                              albumArtist: subtitle,
                              album: isArtist ? null : title,
                              still: OptimizedImage(
                                imageUrl: art,
                                fit: BoxFit.cover,
                                width: double.infinity,
                                height: double.infinity,
                              ),
                              actions: Row(
                                children: [
                                  if (songs.isNotEmpty) ...[
                                    HeroPillButton(
                                      icon: Icons.play_arrow_rounded,
                                      label: l10n.play,
                                      onTap: play,
                                    ),
                                  ],
                                  // Artists: just Play and Follow, as in the design.
                                  if (!isArtist && songs.isNotEmpty) ...[
                                    const SizedBox(width: AppSpacing.s12),
                                    HeroRoundButton(
                                      icon: LucideIcons.shuffle,
                                      size: 48,
                                      onTap: () => play(shuffle: true),
                                    ),
                                  ],
                                  if (!isArtist && songs.isNotEmpty) ...[
                                    const SizedBox(width: AppSpacing.s12),
                                    // Adds the whole album to a playlist, or makes
                                    // a new one named after it.
                                    HeroRoundButton(
                                      icon: LucideIcons.listPlus,
                                      size: 48,
                                      semanticLabel: l10n.addToPlaylists,
                                      onTap: () async {
                                        AppHaptics.light();
                                        final messenger = ScaffoldMessenger.of(
                                          context,
                                        );
                                        final name =
                                            await showAddToPlaylistSheet(
                                              context,
                                              songs,
                                              suggestedName: title,
                                            );
                                        if (name == null) return;
                                        messenger.showSnackBar(
                                          SnackBar(
                                            content: Text(l10n.addedTo(name)),
                                            behavior: SnackBarBehavior.floating,
                                          ),
                                        );
                                      },
                                    ),
                                  ],
                                  // Follow / Save / Owned Playlist menu
                                  Expanded(
                                    child: Align(
                                      alignment: Alignment.centerRight,
                                      child: isArtist
                                          ? follow()
                                          : isOwnedPlaylist &&
                                                playlistId != null
                                          ? PopupMenuButton<String>(
                                              icon: const Icon(
                                                Icons.more_vert,
                                                color: Colors.white,
                                              ),
                                              onSelected: (action) async {
                                                AppHaptics.light();
                                                if (action == 'rename') {
                                                  await _renameYouTubePlaylist(
                                                    playlistId,
                                                    title,
                                                  );
                                                } else if (action == 'delete') {
                                                  await _deleteYouTubePlaylist(
                                                    playlistId,
                                                    title,
                                                  );
                                                } else if (action == 'copy') {
                                                  await PlaylistService.createWithSongs(
                                                    title,
                                                    songs,
                                                  );
                                                  if (!context.mounted) return;
                                                  ScaffoldMessenger.of(
                                                    context,
                                                  ).showHapticSnackBar(
                                                    AppHaptics.success,
                                                    SnackBar(
                                                      content: Text(
                                                        l10n.addedTo(title),
                                                      ),
                                                      behavior: SnackBarBehavior
                                                          .floating,
                                                    ),
                                                  );
                                                }
                                              },
                                              itemBuilder: (_) => [
                                                PopupMenuItem(
                                                  value: 'rename',
                                                  child: Text(
                                                    l10n.renamePlaylist,
                                                  ),
                                                ),
                                                PopupMenuItem(
                                                  value: 'copy',
                                                  child: Text(
                                                    l10n.saveCopyToDevice,
                                                  ),
                                                ),
                                                PopupMenuItem(
                                                  value: 'delete',
                                                  child: Text(
                                                    l10n.deletePlaylist,
                                                    style: const TextStyle(
                                                      color: Colors.redAccent,
                                                    ),
                                                  ),
                                                ),
                                              ],
                                            )
                                          : canSaveCollection
                                          ? saveButton()
                                          : null,
                                    ),
                                  ),
                                ],
                              ),
                            ),
                          ),
                          if (isArtist && songs.isNotEmpty)
                            SliverToBoxAdapter(
                              child: Column(
                                crossAxisAlignment: CrossAxisAlignment.start,
                                children: [
                                  HomeSectionHeader(
                                    title: l10n.topSongs,
                                    padding: const EdgeInsets.fromLTRB(
                                      AppSpacing.s21,
                                      AppSpacing.s15,
                                      AppSpacing.s16,
                                      AppSpacing.s12,
                                    ),
                                    trailing: Row(
                                      mainAxisSize: MainAxisSize.min,
                                      children: [
                                        HeroRoundButton(
                                          icon: Icons.play_arrow_rounded,
                                          size: 41,
                                          fill: AppColors.white10,
                                          onTap: play,
                                        ),
                                        if (p.moreSongsBrowseId != null ||
                                            songs.length > 5) ...[
                                          const SizedBox(width: AppSpacing.s8),
                                          ViewAllHeaderButton(
                                            onTap: () {
                                              Navigator.of(context).push(
                                                drillRoute(
                                                  OnlineViewAllScreen(
                                                    title: l10n.topSongs,
                                                    initialSongs: p.songs,
                                                    browseId:
                                                        p.moreSongsBrowseId,
                                                    params: p.moreSongsParams,
                                                  ),
                                                ),
                                              );
                                            },
                                          ),
                                        ],
                                      ],
                                    ),
                                  ),
                                  _ArtistSongPages(
                                    online: p.songs,
                                    songs: songs,
                                  ),
                                ],
                              ),
                            )
                          else if (!isArtist)
                            SliverList.builder(
                              itemCount: songs.length,
                              itemBuilder: (context, i) {
                                final tile = SongTile(
                                  key: ValueKey(
                                    'online-page-$i-${songs[i].path}',
                                  ),
                                  song: songs[i],
                                  songs: songs,
                                  l10n: l10n,
                                  collectionIndex: i,
                                );
                                if (!isOwnedPlaylist || playlistId == null) {
                                  return tile;
                                }
                                final onlineSong = visibleOnline[i];
                                return Row(
                                  children: [
                                    Expanded(child: tile),
                                    IconButton(
                                      tooltip: l10n.removeFromPlaylist,
                                      icon: const Icon(
                                        LucideIcons.minusCircle,
                                        size: 18,
                                        color: Colors.white54,
                                      ),
                                      onPressed: () async {
                                        AppHaptics.medium();
                                        final messenger = ScaffoldMessenger.of(
                                          context,
                                        );
                                        final ok =
                                            await YtmActivity.removeFromPlaylist(
                                              playlistId,
                                              onlineSong.videoId,
                                              setVideoId: onlineSong.setVideoId,
                                            );
                                        if (!mounted) return;
                                        if (ok) {
                                          setState(
                                            () => _removedVideoIds.add(
                                              onlineSong.videoId,
                                            ),
                                          );
                                          messenger.showSnackBar(
                                            SnackBar(
                                              content: Text(
                                                l10n.removedFromPlaylist,
                                              ),
                                              behavior:
                                                  SnackBarBehavior.floating,
                                            ),
                                          );
                                        } else {
                                          messenger.showSnackBar(
                                            SnackBar(
                                              content: Text(
                                                l10n.ytPlaylistEditFailed,
                                              ),
                                              behavior:
                                                  SnackBarBehavior.floating,
                                            ),
                                          );
                                        }
                                      },
                                    ),
                                  ],
                                );
                              },
                            ),
                          if (isPlaylist && _suggestionsFuture != null)
                            SliverToBoxAdapter(
                              child: _PlaylistSuggestionsSection(
                                future: _suggestionsFuture!,
                                existingVideoIds: {
                                  for (final s in visibleOnline) s.videoId,
                                },
                                ownedPlaylistId: isOwnedPlaylist
                                    ? playlistId
                                    : null,
                                onAddedToOwned: (song) {
                                  setState(() {
                                    _removedVideoIds.remove(song.videoId);
                                    _addedSongs.add(song);
                                  });
                                },
                              ),
                            ),
                          if (p.shelves.isNotEmpty)
                            SliverList.builder(
                              itemCount: p.shelves.length,
                              itemBuilder: (_, i) =>
                                  OnlineShelfView(shelf: p.shelves[i]),
                            ),
                          const SliverToBoxAdapter(
                            child: SizedBox(height: 180),
                          ),
                        ],
                      ),
                      Positioned(
                        top: 0,
                        left: 0,
                        right: 0,
                        child: CollectionHeroBar(
                          controller: _controller,
                          title: title,
                          meta: metaLine,
                          cover: OptimizedImage(
                            imageUrl: art,
                            width: 42,
                            height: 42,
                            borderRadius: BorderRadius.circular(AppRadius.xs),
                          ),
                          onBack: () => Navigator.of(context).maybePop(),
                          trailing: isArtist ? follow(height: 40) : null,
                        ),
                      ),
                    ],
                  );
                },
              ),
            ),
          ),
        ),
      ),
    );
  }
}

/// Follow an artist: joins local taste AND subscribes on YouTube when signed in.
class _FollowButton extends ConsumerWidget {
  const _FollowButton({
    required this.collection,
    required this.title,
    this.thumbnail,
    this.channelId,
    this.initialSubscribed,
    this.height = 48,
  });
  final OnlineCollection collection;
  final String title;
  final String? thumbnail;
  final String? channelId;
  final bool? initialSubscribed;
  final double height;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final l10n = AppLocalizations.of(context)!;
    final artistName = title.isNotEmpty ? title : collection.title;
    final inTaste = ref.watch(
      tasteProvider.select((t) => t.hasArtist(artistName)),
    );
    final accountArtists =
        ref.watch(onlineAccountArtistsProvider).value ?? const [];
    final inAccount = accountArtists.any(
      (a) =>
          (channelId != null && a.browseId == channelId) ||
          a.browseId == collection.browseId ||
          a.title.toLowerCase() == artistName.toLowerCase(),
    );
    final following = inTaste || inAccount || (initialSubscribed == true);

    return HeroPillButton(
      icon: following ? Icons.check_circle_rounded : LucideIcons.plus,
      label: following ? l10n.onlineFollowing : l10n.onlineFollow,
      height: height,
      onTap: () {
        AppHaptics.light();
        final next = !following;
        final resolvedChannel =
            channelId ??
            (collection.browseId.startsWith('UC') ? collection.browseId : null);
        ref
            .read(tasteProvider.notifier)
            .toggleArtist(
              TasteArtist(
                artistName,
                browseId: resolvedChannel ?? collection.browseId,
                thumbnail: thumbnail ?? collection.thumbnail,
              ),
            );
        if (resolvedChannel != null && ref.read(isOnlineConnectedProvider)) {
          unawaited(
            YtmActivity.subscribe(
              resolvedChannel,
              next,
              artist: OnlineCollection(
                browseId: resolvedChannel,
                title: artistName,
                kind: CollectionKind.artist,
                thumbnail: thumbnail ?? collection.thumbnail,
              ),
            ),
          );
        }
      },
    );
  }
}

/// Save / unsave an album or community playlist to YouTube Music Library.
class _SaveCollectionButton extends ConsumerWidget {
  const _SaveCollectionButton({
    required this.collection,
    required this.playlistId,
    this.initialSaved,
    this.height = 48,
  });

  final OnlineCollection collection;
  final String playlistId;
  final bool? initialSaved;
  final double height;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final l10n = AppLocalizations.of(context)!;
    final raw = YtmActivity.rawPlaylistId(playlistId);
    final savedAlbums =
        ref.watch(onlineAccountAlbumsProvider).value ?? const [];
    final savedPlaylists =
        ref.watch(onlineAccountPlaylistsProvider).value ?? const [];
    final inCache =
        savedAlbums.any(
          (a) =>
              a.browseId == collection.browseId ||
              a.playlistId == raw ||
              a.title.toLowerCase() == collection.title.toLowerCase(),
        ) ||
        savedPlaylists.any(
          (p) =>
              p.browseId == collection.browseId ||
              YtmActivity.rawPlaylistId(p.browseId) == raw,
        );
    final saved = inCache || (initialSaved == true);

    return HeroPillButton(
      icon: saved ? Icons.bookmark_rounded : Icons.bookmark_border_rounded,
      label: saved ? l10n.savedInLibrary : l10n.saveToLibrary,
      height: height,
      onTap: () {
        AppHaptics.light();
        unawaited(
          YtmActivity.savePlaylistOrAlbum(
            raw,
            !saved,
            collection: collection.copyWith(playlistId: raw),
          ),
        );
      },
    );
  }
}

/// Suggested songs to add to a YouTube playlist (seeded from playlist radio + YT likes).
class _PlaylistSuggestionsSection extends ConsumerWidget {
  const _PlaylistSuggestionsSection({
    required this.future,
    required this.existingVideoIds,
    required this.ownedPlaylistId,
    required this.onAddedToOwned,
  });

  final Future<List<OnlineSong>> future;
  final Set<String> existingVideoIds;
  final String? ownedPlaylistId;
  final ValueChanged<OnlineSong> onAddedToOwned;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final l10n = AppLocalizations.of(context)!;
    return FutureBuilder<List<OnlineSong>>(
      future: future,
      builder: (context, snap) {
        final raw = snap.data ?? const <OnlineSong>[];
        final items = [
          for (final s in raw)
            if (!existingVideoIds.contains(s.videoId)) s,
        ];
        if (items.isEmpty) return const SizedBox.shrink();

        return Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            HomeSectionHeader(
              label: l10n.suggestedLabel,
              title: l10n.suggestedSongsTitle,
              padding: const EdgeInsets.fromLTRB(
                AppSpacing.s21,
                AppSpacing.s20,
                AppSpacing.s16,
                AppSpacing.s8,
              ),
            ),
            for (final s in items)
              ListTile(
                leading: OnlineArt(url: s.thumbnail, size: 46),
                title: Text(
                  s.title,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: AppFonts.jostStyle(
                    color: Colors.white,
                    fontWeight: FontWeight.w500,
                  ),
                ),
                subtitle: Text(
                  s.artist ?? l10n.unknownArtist,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: AppFonts.jostStyle(
                    color: Colors.white54,
                    fontSize: 13,
                  ),
                ),
                trailing: Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    IconButton(
                      tooltip: l10n.addToPlaylists,
                      icon: Icon(
                        LucideIcons.plus,
                        size: 20,
                        color: Theme.of(context).colorScheme.primary,
                      ),
                      onPressed: () async {
                        AppHaptics.light();
                        final messenger = ScaffoldMessenger.of(context);
                        if (ownedPlaylistId != null) {
                          final ok = await YtmActivity.addToPlaylist(
                            ownedPlaylistId!,
                            [s.videoId],
                          );
                          if (!context.mounted) return;
                          if (ok) {
                            onAddedToOwned(s);
                            messenger.showSnackBar(
                              SnackBar(
                                content: Text(l10n.addedTo(s.title)),
                                behavior: SnackBarBehavior.floating,
                              ),
                            );
                          } else {
                            messenger.showSnackBar(
                              SnackBar(
                                content: Text(l10n.ytPlaylistEditFailed),
                                behavior: SnackBarBehavior.floating,
                              ),
                            );
                          }
                        } else {
                          final name = await showAddToPlaylistSheet(context, [
                            s.toSong(),
                          ]);
                          if (name == null || !context.mounted) return;
                          messenger.showSnackBar(
                            SnackBar(
                              content: Text(l10n.addedTo(name)),
                              behavior: SnackBarBehavior.floating,
                            ),
                          );
                        }
                      },
                    ),
                  ],
                ),
                onTap: () => playOnlineSongs(ref, items, items.indexOf(s)),
              ),
          ],
        );
      },
    );
  }
}

/// Top songs as numbered columns of four that page sideways, the next
/// column peeking in at the edge.
class _ArtistSongPages extends StatelessWidget {
  const _ArtistSongPages({required this.online, required this.songs});

  final List<OnlineSong> online;
  final List<Song> songs;

  static const _perColumn = 4;
  static const _rowHeight = 56.0;
  static const _columnWidth = 330.0;

  @override
  Widget build(BuildContext context) {
    if (songs.isEmpty) return const SizedBox.shrink();
    final columns = (songs.length / _perColumn).ceil();
    Widget column(int c) => Column(
      mainAxisSize: MainAxisSize.min,
      children: [
        for (
          var i = c * _perColumn;
          i < math.min((c + 1) * _perColumn, songs.length);
          i++
        )
          _TopSongRow(online: online, songs: songs, index: i),
      ],
    );
    final height = math.min(_perColumn, songs.length) * _rowHeight;
    if (columns == 1) return column(0);
    return LayoutBuilder(
      builder: (context, constraints) => SizedBox(
        height: height,
        child: PageView.builder(
          controller: PageController(
            viewportFraction: math.min(1, _columnWidth / constraints.maxWidth),
          ),
          padEnds: false,
          physics: const LooperScrollPhysics(),
          itemCount: columns,
          itemBuilder: (context, c) => column(c),
        ),
      ),
    );
  }
}

class _TopSongRow extends ConsumerWidget {
  const _TopSongRow({
    required this.online,
    required this.songs,
    required this.index,
  });

  final List<OnlineSong> online;
  final List<Song> songs;
  final int index;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final song = songs[index];
    final artist = song.artist;
    return InkWell(
      onTap: () => playOnlineSongs(ref, online, index),
      child: SizedBox(
        height: _ArtistSongPages._rowHeight,
        child: Row(
          children: [
            QueueToggle(
              song: song,
              width: 55,
              height: _ArtistSongPages._rowHeight,
              number: Text(
                '${index + 1}',
                textAlign: TextAlign.center,
                style: homeCardTitle(),
              ),
            ),
            OnlineArt(url: online[index].thumbnail, size: 42),
            const SizedBox(width: AppSpacing.s12),
            Expanded(
              child: Column(
                mainAxisAlignment: MainAxisAlignment.center,
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    song.title,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: homeCardTitle(),
                  ),
                  if (artist != null && artist.isNotEmpty)
                    Text(
                      artist,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: homeCardTitle(size: 14).copyWith(color: kHomeGrey),
                    ),
                ],
              ),
            ),
            IconButton(
              icon: const Icon(Icons.more_vert, color: Colors.white),
              tooltip: MaterialLocalizations.of(context).showMenuTooltip,
              onPressed: () => showSongOptionsBottomSheet(
                context: context,
                ref: ref,
                song: song,
                showEqualizerAndTechnicalInfoOptions: false,
              ),
            ),
          ],
        ),
      ),
    );
  }
}

/// Looks the artist called [name] up online, then shows their page in place.
/// With no match (or no connection) it closes and runs [onMissing].
class OnlineArtistByName extends StatefulWidget {
  const OnlineArtistByName({super.key, required this.name, this.onMissing});
  final String name;
  final VoidCallback? onMissing;

  @override
  State<OnlineArtistByName> createState() => _OnlineArtistByNameState();
}

class _OnlineArtistByNameState extends State<OnlineArtistByName> {
  late final Future<OnlineCollection?> _match = _find();

  Future<OnlineCollection?> _find() async {
    try {
      final list = await OnlineApi.searchCollections(
        widget.name,
        CollectionKind.artist,
      );
      final name = widget.name.toLowerCase();
      return list.where((c) => c.title.toLowerCase() == name).firstOrNull ??
          list.firstOrNull;
    } catch (e) {
      LoggerHelper.write('OnlineArtistByName failed', e);
      return null;
    }
  }

  @override
  Widget build(BuildContext context) {
    return FutureBuilder<OnlineCollection?>(
      future: _match,
      builder: (context, snap) {
        final match = snap.data;
        if (match != null) {
          return OnlineCollectionScreen(
            collection: match.copyWith(browseId: onlinePageIdOf(match)),
          );
        }
        if (snap.connectionState == ConnectionState.done) {
          WidgetsBinding.instance.addPostFrameCallback((_) {
            if (!mounted) return;
            final messenger = ScaffoldMessenger.maybeOf(context);
            final l10n = AppLocalizations.of(context)!;
            Navigator.of(context).pop();
            final onMissing = widget.onMissing;
            if (onMissing != null) {
              onMissing();
            } else {
              messenger?.showSnackBar(
                SnackBar(
                  content: Text(l10n.onlineNoResults),
                  behavior: SnackBarBehavior.floating,
                ),
              );
            }
          });
        }
        return Scaffold(
          backgroundColor: Theme.of(context).colorScheme.surface,
          body: SafeArea(
            child: Column(
              children: [
                Padding(
                  padding: const EdgeInsets.fromLTRB(
                    AppSpacing.s20,
                    AppSpacing.s8,
                    AppSpacing.s20,
                    AppSpacing.s8,
                  ),
                  child: SizedBox(
                    height: 48,
                    child: Align(
                      alignment: Alignment.centerLeft,
                      child: HeroRoundButton(
                        icon: LucideIcons.arrowLeft,
                        size: 40,
                        onTap: () => Navigator.of(context).maybePop(),
                      ),
                    ),
                  ),
                ),
                const Expanded(
                  child: Center(child: CircularProgressIndicator()),
                ),
              ],
            ),
          ),
        );
      },
    );
  }
}
