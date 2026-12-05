part of '../screens/search_view.dart';

class _SongResultCard extends ConsumerWidget {
  final Song song;
  final String? searchQuery;
  const _SongResultCard({required this.song, this.searchQuery});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final colorScheme = Theme.of(context).colorScheme;
    final isCurrent = ref.watch(
      playbackProvider.select((s) => s.currentSong?.path == song.path),
    );
    final l10n = AppLocalizations.of(context)!;

    String? lyricSnippet;
    if (searchQuery != null && searchQuery!.isNotEmpty && song.lyrics != null) {
      lyricSnippet = snippets.lyricSnippet(song.lyrics!, searchQuery!);
    }

    final content = Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Row(
          children: [
            ClipRRect(
              borderRadius: BorderRadius.circular(AppRadius.lg),
              child: OptimizedImage(
                imagePath: song.artPath,
                width: 80,
                height: 80,
                fit: BoxFit.cover,
              ),
            ),
            const SizedBox(width: AppSpacing.s20),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    song.title,
                    style: AppFonts.jostStyle(
                      fontSize: 20,
                      fontWeight: FontWeight.normal,
                    ),
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                  ),
                  const SizedBox(height: AppSpacing.s4),
                  Text(
                    song.artist ?? l10n.unknownArtist,
                    style: AppFonts.jostStyle(fontSize: 13, color: Colors.grey),
                  ),
                  if (lyricSnippet == null) ...[
                    const SizedBox(height: AppSpacing.s2),
                    Text(
                      song.album ?? l10n.unknownAlbum,
                      style: AppFonts.jostStyle(
                        fontSize: 12,
                        color: Colors.grey.withValues(alpha: 0.7),
                      ),
                    ),
                  ],
                ],
              ),
            ),
            Container(
              padding: const EdgeInsets.all(AppSpacing.s8),
              decoration: BoxDecoration(
                color: colorScheme.primary,
                shape: BoxShape.circle,
              ),
              child: const Icon(Icons.play_arrow, color: Colors.white),
            ),
          ],
        ),
        if (lyricSnippet != null) ...[
          const SizedBox(height: AppSpacing.s12),
          Container(
            width: double.infinity,
            padding: const EdgeInsets.symmetric(
              horizontal: AppSpacing.s14,
              vertical: AppSpacing.s10,
            ),
            decoration: BoxDecoration(
              color: colorScheme.primary.withValues(alpha: 0.08),
              borderRadius: BorderRadius.circular(AppRadius.lg),
              border: Border.all(
                color: colorScheme.primary.withValues(alpha: 0.15),
                width: 1,
              ),
            ),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Row(
                  children: [
                    Icon(
                      LucideIcons.quote,
                      size: 11,
                      color: colorScheme.primary,
                    ),
                    const SizedBox(width: AppSpacing.s6),
                    Text(
                      l10n.matchingLyrics,
                      style: AppFonts.jostStyle(
                        fontSize: 10,
                        fontWeight: FontWeight.bold,
                        color: colorScheme.primary,
                        letterSpacing: 1.2,
                      ),
                    ),
                  ],
                ),
                const SizedBox(height: AppSpacing.s6),
                highlightedText(
                  text: lyricSnippet,
                  query: searchQuery ?? '',
                  baseStyle: AppFonts.jostStyle(
                    fontSize: 13,
                    color: Colors.white.withValues(alpha: 0.85),
                    fontStyle: FontStyle.italic,
                  ),
                  highlightStyle: AppFonts.jostStyle(
                    fontSize: 13,
                    color: colorScheme.primary,
                    fontWeight: FontWeight.bold,
                    fontStyle: FontStyle.italic,
                    backgroundColor: colorScheme.primary.withValues(
                      alpha: 0.12,
                    ),
                  ),
                ),
              ],
            ),
          ),
        ],
      ],
    );

    return InkWell(
      onTap: () {
        ref.read(lyricsSearchQueryProvider.notifier).clear();
        if (ref.read(settingsProvider).searchPlaysOnlySong) {
          ref.read(playbackProvider.notifier).playOnly(song);
        } else if (song.isOnline) {
          ref.read(playbackProvider.notifier).playOnlineWithRadio(song);
        } else {
          ref.read(playbackProvider.notifier).play(song);
        }
      },
      borderRadius: BorderRadius.circular(AppRadius.xl),
      child: isCurrent
          ? AnimatedContainer(
              duration: AppDurations.medium2,
              curve: AppCurves.standard,
              width: double.infinity,
              padding: const EdgeInsets.all(AppSpacing.s16),
              decoration: BoxDecoration(
                color: colorScheme.primary.withValues(alpha: 0.5),
                borderRadius: BorderRadius.circular(AppRadius.xl),
                border: Border.all(
                  color: colorScheme.primary.withValues(alpha: 0.2),
                ),
              ),
              child: content,
            )
          : Container(
              width: double.infinity,
              padding: const EdgeInsets.all(AppSpacing.s16),
              decoration: BoxDecoration(
                color: Colors.white.withValues(alpha: 0.02),
                borderRadius: BorderRadius.circular(AppRadius.xl),
                border: Border.all(
                  color: Colors.white10.withValues(alpha: 0.05),
                ),
              ),
              child: content,
            ),
    );
  }
}
