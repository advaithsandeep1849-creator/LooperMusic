import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:looper_player/core/theme/app_fonts.dart';
import 'package:looper_player/features/online/data/internet_archive_client.dart';
import 'package:looper_player/features/online/data/internet_archive_provider.dart';
import 'package:looper_player/features/online/data/online_downloader.dart';
import 'package:looper_player/features/online/data/parsers.dart';
import 'package:lucide_icons_flutter/lucide_icons.dart';

/// Minimal search & one-tap download screen for eligible public-domain and
/// Creative Commons original FLAC recordings on the Internet Archive.
class InternetArchiveSearchScreen extends ConsumerStatefulWidget {
  const InternetArchiveSearchScreen({super.key, this.provider});

  final InternetArchiveProvider? provider;

  @override
  ConsumerState<InternetArchiveSearchScreen> createState() =>
      _InternetArchiveSearchScreenState();
}

class _InternetArchiveSearchScreenState
    extends ConsumerState<InternetArchiveSearchScreen> {
  final _titleController = TextEditingController();
  final _artistController = TextEditingController();

  late final InternetArchiveProvider _provider =
      widget.provider ?? InternetArchiveProvider();

  bool _loading = false;
  String? _error;
  List<InternetArchiveDiscoveryResult> _results = const [];

  @override
  void dispose() {
    _titleController.dispose();
    _artistController.dispose();
    super.dispose();
  }

  Future<void> _search() async {
    final title = _titleController.text.trim();
    if (title.isEmpty) return;

    setState(() {
      _loading = true;
      _error = null;
    });

    try {
      final items = await _provider.searchEligibleRecordings(
        title: title,
        artist: _artistController.text.trim(),
      );
      if (!mounted) return;
      setState(() {
        _results = items;
        _loading = false;
      });
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _error = e.toString();
        _loading = false;
      });
    }
  }

  Future<void> _downloadItem(InternetArchiveDiscoveryResult item) async {
    final client = InternetArchiveClient();
    try {
      final meta = await client.getItemMetadata(item.identifier);
      final file = client.selectOriginalFlac(meta, preferredTitle: item.title);
      if (file == null) {
        if (!mounted) return;
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(
            content: Text(
              'No eligible original FLAC file found for this Archive item.',
            ),
          ),
        );
        return;
      }

      final sourceTrackId = InternetArchiveProvider.encodeSourceTrackId(
        item.identifier,
        file.name,
      );
      final song = OnlineSong(
        videoId: sourceTrackId,
        title: file.title ?? item.title,
        artist: file.artist ?? item.creator ?? 'Internet Archive',
        album: file.album ?? item.album,
        durationMs: file.durationSeconds != null
            ? (file.durationSeconds! * 1000).round()
            : null,
        year: item.year,
      );

      await ref.read(downloadsProvider.notifier).enqueueLossless(
        song,
        providerId: 'internet_archive',
        serverId: 'archive.org',
        sourceTrackId: sourceTrackId,
      );

      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text(
            'Queued FLAC from Internet Archive (${item.licenseSummary})',
          ),
        ),
      );
    } catch (e) {
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text('Failed to queue FLAC: $e')),
      );
    } finally {
      client.close();
    }
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      backgroundColor: Colors.black,
      appBar: AppBar(
        backgroundColor: Colors.black,
        title: Text(
          'Internet Archive FLAC',
          style: AppFonts.settingsStyle(
            color: Colors.white,
            fontWeight: FontWeight.w600,
          ),
        ),
      ),
      body: Padding(
        padding: const EdgeInsets.all(16),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            TextField(
              controller: _titleController,
              style: const TextStyle(color: Colors.white),
              decoration: const InputDecoration(
                labelText: 'Recording title',
                labelStyle: TextStyle(color: Colors.white70),
                border: OutlineInputBorder(),
              ),
              textInputAction: TextInputAction.search,
              onSubmitted: (_) => _search(),
            ),
            const SizedBox(height: 10),
            TextField(
              controller: _artistController,
              style: const TextStyle(color: Colors.white),
              decoration: const InputDecoration(
                labelText: 'Creator / Artist (optional)',
                labelStyle: TextStyle(color: Colors.white70),
                border: OutlineInputBorder(),
              ),
              textInputAction: TextInputAction.search,
              onSubmitted: (_) => _search(),
            ),
            const SizedBox(height: 12),
            ElevatedButton.icon(
              onPressed: _loading ? null : _search,
              icon: const Icon(LucideIcons.search),
              label: const Text('Search Eligible FLAC Recordings'),
            ),
            const SizedBox(height: 12),
            if (_loading) const LinearProgressIndicator(),
            if (_error != null)
              Padding(
                padding: const EdgeInsets.only(top: 8),
                child: Text(
                  _error!,
                  style: const TextStyle(color: Colors.redAccent),
                ),
              ),
            Expanded(
              child: _results.isEmpty && !_loading
                  ? Center(
                      child: Text(
                        'Search public-domain and Creative Commons audio on archive.org without an account.',
                        textAlign: TextAlign.center,
                        style: AppFonts.settingsStyle(
                          color: Colors.white54,
                          fontSize: 13,
                        ),
                      ),
                    )
                  : ListView.separated(
                      itemCount: _results.length,
                      separatorBuilder: (_, _) =>
                          const Divider(color: Colors.white12),
                      itemBuilder: (context, index) {
                        final item = _results[index];
                        return ListTile(
                          contentPadding: EdgeInsets.zero,
                          title: Text(
                            item.title,
                            style: AppFonts.settingsStyle(
                              color: Colors.white,
                              fontWeight: FontWeight.w500,
                            ),
                          ),
                          subtitle: Text(
                            [
                              if (item.creator != null) item.creator!,
                              'ID: ${item.identifier}',
                              'License: ${item.licenseSummary}',
                            ].join(' • '),
                            style: AppFonts.settingsStyle(
                              color: Colors.white54,
                              fontSize: 12,
                            ),
                          ),
                          trailing: IconButton(
                            icon: const Icon(
                              LucideIcons.download,
                              color: Colors.white,
                            ),
                            tooltip: 'Download original FLAC',
                            onPressed: () => _downloadItem(item),
                          ),
                        );
                      },
                    ),
            ),
          ],
        ),
      ),
    );
  }
}
