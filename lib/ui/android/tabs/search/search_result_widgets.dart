part of 'android_search_tab.dart';

/// [text] with every occurrence of [query] picked out in the accent colour.
class _Highlighted extends StatelessWidget {
  final String text;
  final String query;
  final TextStyle style;

  const _Highlighted({
    required this.text,
    required this.query,
    required this.style,
  });

  @override
  Widget build(BuildContext context) {
    final lowerText = text.toLowerCase();
    final lowerQuery = query.toLowerCase();
    final spans = <TextSpan>[];
    // Lower-casing can change a string's length in a few scripts; highlighting
    // by index is only safe when it did not.
    if (lowerQuery.isNotEmpty && lowerText.length == text.length) {
      final highlight = style.copyWith(
        color: Theme.of(context).colorScheme.primary,
        fontWeight: FontWeight.w700,
      );
      var start = 0;
      int match;
      while ((match = lowerText.indexOf(lowerQuery, start)) != -1) {
        if (match > start) {
          spans.add(TextSpan(text: text.substring(start, match)));
        }
        start = match + lowerQuery.length;
        spans.add(
          TextSpan(text: text.substring(match, start), style: highlight),
        );
      }
      if (spans.isNotEmpty && start < text.length) {
        spans.add(TextSpan(text: text.substring(start)));
      }
    }
    return Text.rich(
      spans.isEmpty ? TextSpan(text: text) : TextSpan(children: spans),
      style: style,
      maxLines: 1,
      overflow: TextOverflow.ellipsis,
    );
  }
}

/// A section title in Analyze's header style, with an optional pill action
/// ("View All ->", "Clear", ...). [quiet] is a count line ("12 songs").
class _SectionHeader extends StatelessWidget {
  final String title;

  /// Grey line over [title] in the Home sections' two-line style
  /// ("Matching / Songs").
  final String? label;
  final String? actionLabel;
  final VoidCallback? onAction;
  final bool quiet;

  const _SectionHeader({
    required this.title,
    this.label,
    this.actionLabel,
    this.onAction,
    this.quiet = false,
  });

  static const padding = EdgeInsets.fromLTRB(
    AppSpacing.s16,
    AppSpacing.s18,
    AppSpacing.s16,
    0,
  );

  @override
  Widget build(BuildContext context) {
    final action = actionLabel == null
        ? null
        : _Pill(
            label: actionLabel!,
            icon: quiet ? null : LucideIcons.arrowRight,
            onTap: onAction,
          );
    if (!quiet) {
      return HomeSectionHeader(
        label: label,
        title: title,
        trailing: action,
        padding: const EdgeInsets.fromLTRB(
          AppSpacing.s20,
          AppSpacing.s28,
          AppSpacing.s16,
          AppSpacing.s14,
        ),
      );
    }
    return Padding(
      padding: padding.copyWith(bottom: 10),
      child: Row(
        children: [
          Expanded(
            child: Padding(
              padding: const EdgeInsets.only(left: AppSpacing.s4),
              child: Text(
                title,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: AppFonts.jostStyle(
                  color: Colors.white.withValues(alpha: 0.45),
                  fontSize: 12.5,
                ),
              ),
            ),
          ),
          ?action,
        ],
      ),
    );
  }
}

/// A square or round thumbnail: the artwork at [path], or [icon] on a tinted
/// tile when there is none.
class _Thumb extends StatelessWidget {
  final String? path;

  /// An online thumbnail, used when there is no local [path].
  final String? url;
  final IconData icon;
  final bool round;
  final bool accent;
  final double size;

  const _Thumb({
    this.path,
    this.url,
    required this.icon,
    this.round = false,
    this.accent = false,
    this.size = 52,
  });

  @override
  Widget build(BuildContext context) {
    final accentColor = Theme.of(context).colorScheme.primary;
    final fallback = Container(
      width: size,
      height: size,
      color: accent
          ? accentColor.withValues(alpha: 0.14)
          : Colors.white.withValues(alpha: 0.07),
      alignment: Alignment.center,
      child: Icon(
        icon,
        size: size * 0.42,
        color: accent ? accentColor : Colors.white.withValues(alpha: 0.5),
      ),
    );
    final image = path == null && url == null
        ? fallback
        : OptimizedImage(
            imagePath: path,
            imageUrl: path == null ? url : null,
            width: size,
            height: size,
            placeholder: fallback,
          );
    return SizedBox.square(
      dimension: size,
      child: round
          ? ClipOval(child: image)
          : ClipRRect(
              borderRadius: BorderRadius.circular(size * 0.2),
              child: image,
            ),
    );
  }
}

/// One album / artist / playlist / genre match as a full-width row.
class _ResultRow extends StatelessWidget {
  final Widget thumb;
  final String title;
  final String subtitle;
  final String query;
  final VoidCallback onTap;

  const _ResultRow({
    required this.thumb,
    required this.title,
    required this.subtitle,
    required this.query,
    required this.onTap,
  });

  @override
  Widget build(BuildContext context) {
    return InkWell(
      borderRadius: BorderRadius.circular(AppRadius.lg),
      onTap: () {
        AppHaptics.light();
        onTap();
      },
      child: Padding(
        padding: const EdgeInsets.fromLTRB(
          AppSpacing.s10,
          AppSpacing.s8,
          AppSpacing.s8,
          AppSpacing.s8,
        ),
        child: Row(
          children: [
            thumb,
            const SizedBox(width: AppSpacing.s14),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  _Highlighted(
                    text: title,
                    query: query,
                    style: AppFonts.jostStyle(
                      color: Colors.white,
                      fontSize: 16,
                      fontWeight: FontWeight.w500,
                    ),
                  ),
                  const SizedBox(height: AppSpacing.s2),
                  Text(
                    subtitle,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: AppFonts.jostStyle(
                      color: Colors.white.withValues(alpha: 0.5),
                      fontSize: 13,
                    ),
                  ),
                ],
              ),
            ),
            Icon(
              LucideIcons.chevronRight,
              size: 18,
              color: Colors.white.withValues(alpha: 0.3),
            ),
          ],
        ),
      ),
    );
  }
}

class _ArtistBubble extends StatelessWidget {
  final Artist artist;
  final VoidCallback onTap;

  const _ArtistBubble({required this.artist, required this.onTap});

  @override
  Widget build(BuildContext context) {
    return InkWell(
      borderRadius: BorderRadius.circular(AppRadius.lg),
      onTap: () {
        AppHaptics.light();
        onTap();
      },
      child: Padding(
        padding: const EdgeInsets.symmetric(
          horizontal: AppSpacing.s6,
          vertical: AppSpacing.s4,
        ),
        child: SizedBox(
          width: 84,
          child: Column(
            children: [
              _Thumb(
                path: artist.artPath,
                icon: LucideIcons.user,
                round: true,
                size: 80,
              ),
              const SizedBox(height: AppSpacing.s8),
              Text(
                artist.name,
                textAlign: TextAlign.center,
                maxLines: 2,
                overflow: TextOverflow.ellipsis,
                style: AppFonts.jostStyle(
                  color: Colors.white,
                  fontSize: 12,
                  height: 1.2,
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

class _AlbumCard extends StatelessWidget {
  final Album album;
  final VoidCallback onTap;

  const _AlbumCard({required this.album, required this.onTap});

  @override
  Widget build(BuildContext context) {
    final l10n = context.l10n;
    return InkWell(
      borderRadius: BorderRadius.circular(AppRadius.lg),
      onTap: () {
        AppHaptics.light();
        onTap();
      },
      child: Padding(
        padding: const EdgeInsets.symmetric(
          horizontal: AppSpacing.s6,
          vertical: AppSpacing.s4,
        ),
        child: SizedBox(
          width: 124,
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              _Thumb(path: album.artPath, icon: LucideIcons.disc3, size: 124),
              const SizedBox(height: AppSpacing.s8),
              Text(
                album.name,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: AppFonts.jostStyle(
                  color: Colors.white,
                  fontSize: 13,
                  fontWeight: FontWeight.w600,
                ),
              ),
              Text(
                album.artist ?? l10n.unknownArtist,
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
      ),
    );
  }
}

/// The best-matching song, as a card that plays it on tap. Shows the lyric
/// line that matched when the title itself did not.
class _TopResultCard extends ConsumerWidget {
  final Song song;
  final String query;
  final VoidCallback onPlay;

  const _TopResultCard({
    required this.song,
    required this.query,
    required this.onPlay,
  });

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final l10n = context.l10n;
    final colorScheme = Theme.of(context).colorScheme;
    final isCurrent = ref.watch(
      playbackProvider.select((s) => s.currentSong?.path == song.path),
    );
    final lyrics = song.lyrics;
    final snippet =
        lyrics == null || song.title.toLowerCase().contains(query.toLowerCase())
        ? null
        : lyricSnippet(lyrics, query);

    return Material(
      color: isCurrent
          ? colorScheme.primary.withValues(alpha: 0.18)
          : Colors.white.withValues(alpha: 0.055),
      borderRadius: BorderRadius.circular(AppRadius.lg),
      clipBehavior: Clip.antiAlias,
      child: InkWell(
        onTap: () {
          AppHaptics.light();
          onPlay();
          ref.read(lyricsSearchQueryProvider.notifier).clear();
          if (ref.read(settingsProvider).searchPlaysOnlySong) {
            ref.read(playbackProvider.notifier).playOnly(song);
          } else if (song.isOnline) {
            ref.read(playbackProvider.notifier).playOnlineWithRadio(song);
          } else {
            ref.read(playbackProvider.notifier).play(song);
          }
        },
        child: Padding(
          padding: const EdgeInsets.all(AppSpacing.s14),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Row(
                children: [
                  _Thumb(path: song.artPath, icon: LucideIcons.music, size: 76),
                  const SizedBox(width: AppSpacing.s16),
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        _Highlighted(
                          text: song.title,
                          query: query,
                          style: AppFonts.jostStyle(
                            color: Colors.white,
                            fontSize: 19,
                            fontWeight: FontWeight.w600,
                          ),
                        ),
                        const SizedBox(height: AppSpacing.s4),
                        _Highlighted(
                          text: song.artist ?? l10n.unknownArtist,
                          query: query,
                          style: AppFonts.jostStyle(
                            color: Colors.white.withValues(alpha: 0.6),
                            fontSize: 14,
                          ),
                        ),
                        const SizedBox(height: AppSpacing.s2),
                        Text(
                          song.album ?? l10n.unknownAlbum,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: AppFonts.jostStyle(
                            color: Colors.white.withValues(alpha: 0.4),
                            fontSize: 12,
                          ),
                        ),
                      ],
                    ),
                  ),
                  const SizedBox(width: AppSpacing.s12),
                  Container(
                    width: 44,
                    height: 44,
                    decoration: BoxDecoration(
                      color: colorScheme.primary,
                      shape: BoxShape.circle,
                    ),
                    child: Icon(
                      Icons.play_arrow_rounded,
                      color: colorScheme.onPrimary,
                      size: 26,
                    ),
                  ),
                ],
              ),
              if (snippet != null) ...[
                const SizedBox(height: AppSpacing.s12),
                Row(
                  children: [
                    Icon(
                      LucideIcons.quote,
                      size: 12,
                      color: colorScheme.primary,
                    ),
                    const SizedBox(width: AppSpacing.s8),
                    Expanded(
                      child: _Highlighted(
                        text: snippet,
                        query: query,
                        style: AppFonts.jostStyle(
                          color: Colors.white.withValues(alpha: 0.75),
                          fontSize: 13,
                          fontStyle: FontStyle.italic,
                        ),
                      ),
                    ),
                  ],
                ),
              ],
            ],
          ),
        ),
      ),
    );
  }
}

/// YouTube results for one card kind under a filter chip (Artists, Albums,
/// Playlists), loading the next page as the list end scrolls into view.
class _OnlineCardsSliver extends ConsumerStatefulWidget {
  const _OnlineCardsSliver({
    required this.query,
    required this.kind,
    required this.onRemember,
  });
  final String query;
  final CollectionKind kind;
  final VoidCallback onRemember;

  @override
  ConsumerState<_OnlineCardsSliver> createState() => _OnlineCardsSliverState();
}

class _OnlineCardsSliverState extends ConsumerState<_OnlineCardsSliver> {
  /// Cursors already auto-loaded once; a failed one waits for a tap.
  String? _autoLoaded;
  String? _failed;

  @override
  void initState() {
    super.initState();
    _search();
  }

  @override
  void didUpdateWidget(_OnlineCardsSliver old) {
    super.didUpdateWidget(old);
    if (old.query != widget.query) _search();
  }

  void _search() {
    final q = widget.query;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) ref.read(onlineSearchProvider.notifier).search(q);
    });
  }

  Future<void> _more(String token) async {
    final ok = await ref
        .read(onlineSearchProvider.notifier)
        .loadMoreCards(widget.kind);
    if (mounted) setState(() => _failed = ok ? null : token);
  }

  @override
  Widget build(BuildContext context) {
    if (!ref.watch(onlineActiveProvider)) {
      return const SliverToBoxAdapter(child: SizedBox.shrink());
    }
    final l10n = context.l10n;
    final s = ref.watch(onlineSearchProvider);
    final cards = s.cardsOf(widget.kind);
    final token = s.cardTokens[widget.kind];
    final loadingMore = s.cardsLoading.contains(widget.kind);
    final isArtist = widget.kind == CollectionKind.artist;
    final fallbackSubtitle = switch (widget.kind) {
      CollectionKind.artist => l10n.artist,
      CollectionKind.album => l10n.albums,
      CollectionKind.playlist => l10n.playlists,
    };
    if (cards.isEmpty && !s.loading) {
      return const SliverToBoxAdapter(child: SizedBox.shrink());
    }

    return SliverMainAxisGroup(
      slivers: [
        const SliverToBoxAdapter(child: SizedBox(height: AppSpacing.s10)),
        searchCardSliver(
          SliverList.builder(
            itemCount: cards.length,
            itemBuilder: (context, i) {
              final c = cards[i];
              return _ResultRow(
                thumb: _Thumb(
                  url: c.thumbnail,
                  icon: isArtist ? LucideIcons.user : LucideIcons.disc3,
                  round: isArtist,
                ),
                title: c.title,
                subtitle: c.subtitle ?? fallbackSubtitle,
                query: widget.query,
                onTap: () {
                  widget.onRemember();
                  openOnlineCollection(context, c);
                },
              );
            },
          ),
        ),
        if (token != null)
          // A lazy list, so the footer builds (and loads) only when it
          // scrolls near the screen.
          SliverList.builder(
            itemCount: 1,
            itemBuilder: (context, _) {
              final failed = _failed == token && !loadingMore;
              if (!failed && !loadingMore && _autoLoaded != token) {
                _autoLoaded = token;
                WidgetsBinding.instance.addPostFrameCallback((_) {
                  if (mounted) _more(token);
                });
              }
              return Center(
                child: failed
                    ? TextButton(
                        onPressed: () => _more(token),
                        child: Text(l10n.onlineLoadMore),
                      )
                    : const Padding(
                        padding: EdgeInsets.all(AppSpacing.s16),
                        child: CircularProgressIndicator(strokeWidth: 2),
                      ),
              );
            },
          ),
      ],
    );
  }
}
