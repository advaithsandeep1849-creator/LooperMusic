import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:looper_player/features/library/domain/models/models.dart';
import 'package:looper_player/features/online/data/online_playback.dart';
import 'package:looper_player/features/online/presentation/online_widgets.dart';
import 'package:looper_player/features/sources/data/source_registry.dart';
import 'package:looper_player/features/sources/domain/music_source.dart';
import 'package:looper_player/features/sources/presentation/sources_providers.dart';
import 'package:looper_player/features/library/presentation/widgets/songs/song_tile.dart';
import 'package:looper_player/l10n/app_localizations.dart';

/// Renders one section per enabled non-YouTube source above YouTube results
/// (`docs/lossless/09`).
class SourceSearchSliver extends ConsumerStatefulWidget {
  const SourceSearchSliver({super.key, required this.query});

  final String query;

  @override
  ConsumerState<SourceSearchSliver> createState() => _SourceSearchSliverState();
}

class _SourceSearchSliverState extends ConsumerState<SourceSearchSliver> {
  int _generation = 0;
  final Map<String, ({String label, List<Song> songs})> _sections = {};

  @override
  void initState() {
    super.initState();
    _runSearch();
  }

  @override
  void didUpdateWidget(SourceSearchSliver old) {
    super.didUpdateWidget(old);
    if (old.query != widget.query) _runSearch();
  }

  void _runSearch() {
    final q = widget.query.trim();
    final gen = ++_generation;
    _sections.clear();
    if (q.length < 2) return;

    unawaited(() async {
      final sources = await SourceRegistry.instance.activeSources();
      final extra = sources.where((s) => !s.kind.name.contains('youtube'));
      for (final src in extra) {
        unawaited(_searchOne(src, q, gen));
      }
    }());
  }

  Future<void> _searchOne(MusicSource src, String query, int gen) async {
    try {
      final rows = await src
          .search(query, limit: 15)
          .timeout(const Duration(milliseconds: 3500));
      if (!mounted || gen != _generation || rows.isEmpty) return;

      final filtered = <Song>[];
      for (final r in rows) {
        final twin = await OnlinePlayback.localTwin(r);
        if (twin == null) filtered.add(r);
      }
      if (!mounted || gen != _generation || filtered.isEmpty) return;

      setState(() {
        _sections[src.configId] = (label: src.displayName, songs: filtered);
      });
    } catch (_) {
      // Failed or slow source is silently omitted from search.
    }
  }

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context)!;
    final configs = ref.watch(sourceRegistryProvider);
    final ordered = [
      for (final c in configs)
        if (!c.isYouTube && _sections.containsKey(c.id)) _sections[c.id]!,
    ];
    if (ordered.isEmpty) {
      return const SliverToBoxAdapter(child: SizedBox.shrink());
    }

    return SliverMainAxisGroup(
      slivers: [
        for (final sec in ordered) ...[
          SliverToBoxAdapter(
            child: OnlineSectionTitle('From ${sec.label}'),
          ),
          SliverList.builder(
            itemCount: sec.songs.length,
            itemBuilder: (context, i) {
              final song = sec.songs[i];
              return SongTile(
                key: ValueKey('src-${song.path}'),
                song: song,
                songs: const [],
                searchQuery: widget.query,
                l10n: l10n,
              );
            },
          ),
        ],
      ],
    );
  }
}
