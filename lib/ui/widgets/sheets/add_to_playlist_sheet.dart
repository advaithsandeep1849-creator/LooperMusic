import 'package:looper_player/core/motion/app_routes.dart';
import 'package:looper_player/core/motion/looper_scroll_physics.dart';
import 'package:looper_player/core/utils/motion.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:isar_community/isar.dart';
import 'package:looper_player/core/services/haptics/app_haptics.dart';
import 'package:looper_player/core/services/storage/db_service.dart';
import 'package:looper_player/core/theme/app_fonts.dart';
import 'package:looper_player/core/utils/l10n.dart';
import 'package:looper_player/features/online/data/parsers.dart';
import 'package:looper_player/features/online/data/ytm_activity.dart';
import 'package:looper_player/features/online/presentation/online_providers.dart';
import 'package:looper_player/features/playlists/data/services/playlist_service.dart';
import 'package:looper_player/features/playlists/presentation/screens/playlist_view.dart';
import 'package:looper_player/features/playlists/presentation/widgets/playlist_artwork.dart';
import 'package:looper_player/ui/android/widgets/premium_section.dart';
import 'package:looper_player/ui/widgets/common/optimized_image.dart';
import 'package:looper_player/ui/widgets/sheets/app_bottom_sheet.dart';
import 'package:lucide_icons_flutter/lucide_icons.dart';

import 'package:looper_player/core/theme/app_tokens.dart';

/// Picks a local or YouTube Music playlist for [songs] from a bottom sheet -
/// each playlist with its cover and song count, plus buttons to create a new
/// local or YouTube playlist - and adds them.
/// Returns the playlist's name, or null if the sheet was dismissed or failed.
///
/// [suggestedName] pre-fills the new-playlist name field.
Future<String?> showAddToPlaylistSheet(
  BuildContext context,
  List<Song> songs, {
  String suggestedName = '',
}) async {
  if (songs.isEmpty) return null;
  final choice = await showModalBottomSheet<Object>(
    context: context,
    useRootNavigator: true,
    isScrollControlled: true,
    backgroundColor: Colors.transparent,
    builder: (_) => _AddToPlaylistSheet(songs: songs),
  );
  if (choice == null || !context.mounted) return null;

  if (choice is Playlist) {
    await PlaylistService.addSongsToPlaylist(choice, songs);
    return choice.name;
  }

  final onlineIds = [
    for (final s in songs)
      if (s.isOnline && s.videoId != null && s.videoId!.isNotEmpty) s.videoId!,
  ];

  if (choice is OnlineCollection) {
    if (onlineIds.isEmpty) {
      _showToast(context, context.l10n.ytPlaylistNeedsOnlineSongs);
      return null;
    }
    final ok = await YtmActivity.addToPlaylist(choice.browseId, onlineIds);
    if (!context.mounted) return null;
    if (!ok) {
      _showToast(context, context.l10n.ytPlaylistEditFailed);
      return null;
    }
    final skipped = songs.length - onlineIds.length;
    if (skipped > 0) {
      _showToast(context, context.l10n.ytPlaylistLocalSkipped(skipped));
    }
    return choice.title;
  }

  if (choice == _createNewYouTube) {
    if (onlineIds.isEmpty) {
      _showToast(context, context.l10n.ytPlaylistNeedsOnlineSongs);
      return null;
    }
    final created = await showCreateYouTubePlaylistDialog(
      context,
      suggestedName: suggestedName,
    );
    if (created == null || !context.mounted) return null;
    final browseId = await YtmActivity.createPlaylist(
      created.name,
      privacyStatus: created.privacy,
      videoIds: onlineIds,
    );
    if (!context.mounted) return null;
    if (browseId == null) {
      _showToast(context, context.l10n.ytPlaylistEditFailed);
      return null;
    }
    final skipped = songs.length - onlineIds.length;
    if (skipped > 0) {
      _showToast(context, context.l10n.ytPlaylistLocalSkipped(skipped));
    }
    return created.name;
  }

  final name = await _askPlaylistName(context, suggestedName);
  if (name == null || !context.mounted) return null;
  // Playlist names are unique, so "new" with a name already in use adds to
  // that playlist instead of failing.
  final sameName = await DbService.isar.playlists
      .filter()
      .nameEqualTo(name)
      .findFirst();
  if (sameName != null) {
    await PlaylistService.addSongsToPlaylist(sameName, songs);
  } else {
    await PlaylistService.createWithSongs(name, songs);
  }
  return name;
}

void _showToast(BuildContext context, String msg) {
  ScaffoldMessenger.maybeOf(context)
    ?..clearSnackBars()
    ..showSnackBar(
      SnackBar(content: Text(msg), behavior: SnackBarBehavior.floating),
    );
}

/// Popped from the sheet when "New Playlist" is tapped.
const _createNew = Object();

/// Popped from the sheet when "New YouTube Playlist" is tapped.
const _createNewYouTube = Object();

/// Prompts for a YouTube playlist name and privacy (`PRIVATE` / `UNLISTED` / `PUBLIC`).
Future<({String name, String privacy})?> showCreateYouTubePlaylistDialog(
  BuildContext context, {
  String suggestedName = '',
}) {
  final l10n = context.l10n;
  final controller = TextEditingController(text: suggestedName)
    ..selection = TextSelection(
      baseOffset: 0,
      extentOffset: suggestedName.length,
    );
  var privacy = 'PRIVATE';
  return showTaskDialog<({String name, String privacy})>(
    context: context,
    builder: (dialogContext) => StatefulBuilder(
      builder: (dialogContext, setLocal) {
        void submit() {
          final name = controller.text.trim();
          if (name.isNotEmpty) {
            Navigator.pop(dialogContext, (name: name, privacy: privacy));
          }
        }

        return AlertDialog(
          backgroundColor: Theme.of(dialogContext).colorScheme.surfaceContainer,
          title: Text(l10n.newYouTubePlaylist),
          content: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              TextField(
                controller: controller,
                autofocus: true,
                textInputAction: TextInputAction.done,
                onSubmitted: (_) => submit(),
                decoration: InputDecoration(hintText: l10n.playlistNameHint),
              ),
              const SizedBox(height: AppSpacing.s12),
              SegmentedButton<String>(
                segments: [
                  ButtonSegment(
                    value: 'PRIVATE',
                    label: Text(l10n.privacyPrivate),
                  ),
                  ButtonSegment(
                    value: 'UNLISTED',
                    label: Text(l10n.privacyUnlisted),
                  ),
                  ButtonSegment(
                    value: 'PUBLIC',
                    label: Text(l10n.privacyPublic),
                  ),
                ],
                selected: {privacy},
                onSelectionChanged: (v) => setLocal(() => privacy = v.first),
              ),
            ],
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(dialogContext),
              child: Text(l10n.cancel),
            ),
            TextButton(onPressed: submit, child: Text(l10n.create)),
          ],
        );
      },
    ),
  ).whenComplete(controller.dispose);
}

Future<String?> _askPlaylistName(BuildContext context, String suggested) {
  final l10n = context.l10n;
  final controller = TextEditingController(text: suggested)
    ..selection = TextSelection(baseOffset: 0, extentOffset: suggested.length);
  return showTaskDialog<String>(
    context: context,
    builder: (dialogContext) {
      void submit() {
        final name = controller.text.trim();
        if (name.isNotEmpty) Navigator.pop(dialogContext, name);
      }

      return AlertDialog(
        backgroundColor: Theme.of(dialogContext).colorScheme.surfaceContainer,
        title: Text(l10n.newPlaylist),
        content: TextField(
          controller: controller,
          autofocus: true,
          textInputAction: TextInputAction.done,
          onSubmitted: (_) => submit(),
          decoration: InputDecoration(hintText: l10n.playlistNameHint),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(dialogContext),
            child: Text(l10n.cancel),
          ),
          TextButton(onPressed: submit, child: Text(l10n.create)),
        ],
      );
    },
  ).whenComplete(controller.dispose);
}

bool _isEditableYouTubePlaylist(OnlineCollection c) {
  if (c.kind != CollectionKind.playlist || c.isRadio) return false;
  final raw = YtmActivity.rawPlaylistId(c.browseId);
  // Skip auto/editorial playlists that are never directly editable.
  if (raw == 'LM' || raw == 'SE' || raw.startsWith('RD')) return false;
  return true;
}

class _AddToPlaylistSheet extends ConsumerWidget {
  final List<Song> songs;

  const _AddToPlaylistSheet({required this.songs});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final l10n = context.l10n;
    final playlists = ref.watch(playlistProvider);
    final isConnected = ref.watch(isOnlineConnectedProvider);
    final hasOnlineSongs = songs.any(
      (s) => s.isOnline && s.videoId != null && s.videoId!.isNotEmpty,
    );
    final ytPlaylistsAll = isConnected && hasOnlineSongs
        ? (ref.watch(onlineAccountPlaylistsProvider).value ??
              const <OnlineCollection>[])
        : const <OnlineCollection>[];
    final ytPlaylists = [
      for (final p in ytPlaylistsAll)
        if (_isEditableYouTubePlaylist(p)) p,
    ]..sort((a, b) => (b.isOwned ? 1 : 0).compareTo(a.isOwned ? 1 : 0));

    final accent = Theme.of(context).colorScheme.primary;
    final paths = {for (final song in songs) song.path};
    final showYtSection = isConnected && hasOnlineSongs;

    return AppBottomSheetContainer(
      padding: const EdgeInsets.fromLTRB(
        AppSpacing.s16,
        AppSpacing.s16,
        AppSpacing.s16,
        AppSpacing.s12,
      ),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Text(
            l10n.addToPlaylists,
            textAlign: TextAlign.center,
            style: AppFonts.jostStyle(
              fontSize: 18,
              fontWeight: FontWeight.bold,
              color: Colors.white,
            ),
          ),
          const SizedBox(height: AppSpacing.s16),
          Row(
            children: [
              Expanded(
                child: PremiumSection(
                  borderRadius: BorderRadius.circular(AppRadius.xl),
                  height: 56,
                  useExpanded: false,
                  onTap: () {
                    AppHaptics.light();
                    Navigator.pop(context, _createNew);
                  },
                  child: Row(
                    mainAxisAlignment: MainAxisAlignment.center,
                    children: [
                      Icon(LucideIcons.plus, size: 20, color: accent),
                      const SizedBox(width: AppSpacing.s8),
                      Flexible(
                        child: Text(
                          l10n.newPlaylist,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: AppFonts.jostStyle(
                            fontSize: 15,
                            fontWeight: FontWeight.w600,
                            color: accent,
                          ),
                        ),
                      ),
                    ],
                  ),
                ),
              ),
              if (showYtSection) ...[
                const SizedBox(width: AppSpacing.s8),
                Expanded(
                  child: PremiumSection(
                    borderRadius: BorderRadius.circular(AppRadius.xl),
                    height: 56,
                    useExpanded: false,
                    onTap: () {
                      AppHaptics.light();
                      Navigator.pop(context, _createNewYouTube);
                    },
                    child: Row(
                      mainAxisAlignment: MainAxisAlignment.center,
                      children: [
                        Icon(LucideIcons.cloudUpload, size: 20, color: accent),
                        const SizedBox(width: AppSpacing.s8),
                        Flexible(
                          child: Text(
                            l10n.newYouTubePlaylist,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: AppFonts.jostStyle(
                              fontSize: 15,
                              fontWeight: FontWeight.w600,
                              color: accent,
                            ),
                          ),
                        ),
                      ],
                    ),
                  ),
                ),
              ],
            ],
          ),
          const SizedBox(height: AppSpacing.s12),
          if (playlists.isEmpty && !showYtSection)
            Padding(
              padding: const EdgeInsets.symmetric(vertical: AppSpacing.s24),
              child: Text(
                l10n.noPlaylistsCreated,
                textAlign: TextAlign.center,
                style: AppFonts.jostStyle(
                  color: Colors.white.withValues(alpha: 0.5),
                ),
              ),
            )
          else
            ConstrainedBox(
              constraints: BoxConstraints(
                maxHeight: MediaQuery.sizeOf(context).height * 0.52,
              ),
              child: ListView(
                shrinkWrap: true,
                physics: const LooperScrollPhysics(),
                children: [
                  if (showYtSection && ytPlaylists.isNotEmpty) ...[
                    Padding(
                      padding: const EdgeInsets.fromLTRB(
                        AppSpacing.s4,
                        AppSpacing.s4,
                        AppSpacing.s4,
                        AppSpacing.s6,
                      ),
                      child: Row(
                        children: [
                          Icon(
                            LucideIcons.cloud,
                            size: 13,
                            color: accent.withValues(alpha: 0.85),
                          ),
                          const SizedBox(width: AppSpacing.s6),
                          Text(
                            l10n.youtubeMusicPlaylists,
                            style: AppFonts.jostStyle(
                              fontSize: 12,
                              fontWeight: FontWeight.w600,
                              color: Colors.white70,
                            ),
                          ),
                        ],
                      ),
                    ),
                    for (final ytPlaylist in ytPlaylists)
                      BouncyTap(
                        pressedScale: 0.97,
                        onTap: () {
                          AppHaptics.light();
                          Navigator.pop(context, ytPlaylist);
                        },
                        child: Padding(
                          padding: const EdgeInsets.symmetric(
                            horizontal: AppSpacing.s4,
                            vertical: AppSpacing.s6,
                          ),
                          child: Row(
                            children: [
                              ClipRRect(
                                borderRadius: BorderRadius.circular(
                                  AppRadius.ml,
                                ),
                                child: SizedBox(
                                  width: 52,
                                  height: 52,
                                  child: OptimizedImage(
                                    imageUrl: ytPlaylist.thumbnail,
                                    fit: BoxFit.cover,
                                    placeholder: Container(
                                      color: Colors.white.withValues(
                                        alpha: 0.06,
                                      ),
                                      child: const Icon(
                                        LucideIcons.listMusic,
                                        color: Colors.white38,
                                      ),
                                    ),
                                  ),
                                ),
                              ),
                              const SizedBox(width: AppSpacing.s14),
                              Expanded(
                                child: Column(
                                  crossAxisAlignment: CrossAxisAlignment.start,
                                  children: [
                                    Text(
                                      ytPlaylist.title,
                                      maxLines: 1,
                                      overflow: TextOverflow.ellipsis,
                                      style: AppFonts.jostStyle(
                                        fontSize: 15,
                                        fontWeight: FontWeight.w600,
                                        color: Colors.white,
                                      ),
                                    ),
                                    const SizedBox(height: AppSpacing.s2),
                                    Text(
                                      ytPlaylist.subtitle ?? 'YouTube Music',
                                      maxLines: 1,
                                      overflow: TextOverflow.ellipsis,
                                      style: AppFonts.jostStyle(
                                        fontSize: 13,
                                        color: Colors.white.withValues(
                                          alpha: 0.5,
                                        ),
                                      ),
                                    ),
                                  ],
                                ),
                              ),
                              Icon(
                                LucideIcons.cloud,
                                size: 16,
                                color: Colors.white38,
                              ),
                            ],
                          ),
                        ),
                      ),
                    if (playlists.isNotEmpty) ...[
                      const SizedBox(height: AppSpacing.s10),
                      Padding(
                        padding: const EdgeInsets.fromLTRB(
                          AppSpacing.s4,
                          AppSpacing.s2,
                          AppSpacing.s4,
                          AppSpacing.s6,
                        ),
                        child: Text(
                          l10n.onDevicePlaylists,
                          style: AppFonts.jostStyle(
                            fontSize: 12,
                            fontWeight: FontWeight.w600,
                            color: Colors.white70,
                          ),
                        ),
                      ),
                    ],
                  ],
                  for (final playlist in playlists) ...[
                    Builder(
                      builder: (context) {
                        final hasAll = paths.every(playlist.songPaths.contains);
                        return BouncyTap(
                          pressedScale: 0.97,
                          onTap: () {
                            AppHaptics.light();
                            Navigator.pop(context, playlist);
                          },
                          child: Padding(
                            padding: const EdgeInsets.symmetric(
                              horizontal: AppSpacing.s4,
                              vertical: AppSpacing.s6,
                            ),
                            child: Row(
                              children: [
                                PlaylistArtwork(
                                  songPaths: playlist.songPaths,
                                  coverPath: playlist.coverPath,
                                  size: 52,
                                  borderRadius: BorderRadius.circular(
                                    AppRadius.ml,
                                  ),
                                ),
                                const SizedBox(width: AppSpacing.s14),
                                Expanded(
                                  child: Column(
                                    crossAxisAlignment:
                                        CrossAxisAlignment.start,
                                    children: [
                                      Text(
                                        playlist.name,
                                        maxLines: 1,
                                        overflow: TextOverflow.ellipsis,
                                        style: AppFonts.jostStyle(
                                          fontSize: 15,
                                          fontWeight: FontWeight.w600,
                                          color: Colors.white,
                                        ),
                                      ),
                                      const SizedBox(height: AppSpacing.s2),
                                      Text(
                                        l10n.songsCount(
                                          playlist.songPaths.length,
                                        ),
                                        style: AppFonts.jostStyle(
                                          fontSize: 13,
                                          color: Colors.white.withValues(
                                            alpha: 0.5,
                                          ),
                                        ),
                                      ),
                                    ],
                                  ),
                                ),
                                AnimatedSwitcher(
                                  duration: Motion.reducedOf(context)
                                      ? Duration.zero
                                      : AppDurations.short3,
                                  child: hasAll
                                      ? Icon(
                                          LucideIcons.checkCircle2,
                                          key: const ValueKey('checked'),
                                          size: 20,
                                          color: accent,
                                        )
                                      : const SizedBox.shrink(
                                          key: ValueKey('unchecked'),
                                        ),
                                ),
                              ],
                            ),
                          ),
                        );
                      },
                    ),
                  ],
                ],
              ),
            ),
        ],
      ),
    );
  }
}
