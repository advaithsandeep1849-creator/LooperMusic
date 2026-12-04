import 'package:looper_player/core/services/storage/db_service.dart';

import '../domain/ai_models.dart';
import 'ai_client.dart';
import 'ai_response_parser.dart';
import 'ai_settings_store.dart';

/// Hybrid Option A + B analyzer:
/// - Option A: Batch-analyzes offline songs and caches subgenres, energy (0..1),
///   moods, and vibe in [AiSettingsStore].
/// - Option B: Analyzes untagged/uncertain songs on demand when generating a
///   queue or playlist.
class AiLibraryAnalyzer {
  AiLibraryAnalyzer({
    AiSettingsStore? store,
    this.batchSize = 15,
  }) : _store = store ?? AiSettingsStore.instance;

  final AiSettingsStore _store;
  final int batchSize;

  static const _systemPrompt = '''
You are a music metadata & audio-vibe classifier.
Given a numbered list of songs (title, artist, album, existing genre, filename), classify each song's:
- "i": integer index from the input
- "sg": array of 1-3 specific lowercase subgenres (e.g. "phonk", "drift phonk", "brazilian phonk", "trap", "synthwave", "lofi hip-hop", "boom bap", "rock", "edm", "pop", "bollywood", "classical")
- "e": energy level float from 0.0 (ambient/sleep) to 1.0 (extreme/aggressive/high-tempo workout)
- "m": array of 1-3 lowercase moods (e.g. "energetic", "aggressive", "dark", "chill", "melancholic", "uplifting", "driving", "romantic")
- "v": 2-4 word vibe summary

Rules:
- Output ONLY a raw JSON array. No markdown, no commentary.
- Be accurate about subgenres like phonk (e.g. Kordhell, DVRST, Ghostface Playa, Freddie Dredd, Interworld, Hensonn, MoonDeity, KXNVRA, Playaphonk, drift/cowbell phonk) vs regular hip-hop/pop.
- Be accurate about energy: high-BPM / heavy bass / distortion / workout tracks >= 0.72; chill/lofi/ballads <= 0.40.
''';

  /// Analyzes all [songs] that do not yet have a cached [SongAiTag].
  /// Returns the number of newly analyzed songs.
  Future<int> analyzeUntaggedSongs({
    required List<Song> songs,
    required AiClient client,
    int? maxSongsToAnalyze,
    void Function(int completed, int total)? onProgress,
    bool Function()? isCancelled,
  }) async {
    final offlineSongs = songs.where((s) => !s.isOnline).toList();
    final existing = await _store.loadSongTags();
    var pending =
        offlineSongs.where((s) => !existing.containsKey(s.path)).toList();

    if (maxSongsToAnalyze != null && pending.length > maxSongsToAnalyze) {
      pending = pending.take(maxSongsToAnalyze).toList();
    }

    if (pending.isEmpty) {
      onProgress?.call(offlineSongs.length, offlineSongs.length);
      return 0;
    }

    var newlyTagged = 0;
    final totalPending = pending.length;

    for (var offset = 0; offset < pending.length; offset += batchSize) {
      if (isCancelled?.call() == true) break;
      if (offset > 0) {
        // Pace consecutive batches to avoid bursting free-tier TPM limits.
        await Future<void>.delayed(const Duration(milliseconds: 1200));
        if (isCancelled?.call() == true) break;
      }

      final end = (offset + batchSize).clamp(0, pending.length);
      final batch = pending.sublist(offset, end);

      final promptBuffer = StringBuffer('Classify these songs:\n');
      for (var i = 0; i < batch.length; i++) {
        final s = batch[i];
        final fileName = s.path.split(RegExp(r'[/\\]')).last;
        promptBuffer.writeln(
          '$i | title="${_clean(s.title)}" | artist="${_clean(s.artist)}" | album="${_clean(s.album)}" | genre="${_clean(s.genre)}" | file="${_clean(fileName)}"',
        );
      }

      final raw = await _generateWithRateLimitRetry(
        client: client,
        userPrompt: promptBuffer.toString(),
        isCancelled: isCancelled,
      );

      final parsed = AiResponseParser.extractJsonArray(raw);
      if (parsed != null) {
        final updates = <String, SongAiTag>{};
        final now = DateTime.now();
        for (final item in parsed) {
          if (item is! Map) continue;
          final idx = (item['i'] as num?)?.toInt();
          if (idx == null || idx < 0 || idx >= batch.length) continue;
          final song = batch[idx];
          updates[song.path] = SongAiTag(
            songPath: song.path,
            subgenres: (item['sg'] as List? ?? const [])
                .map((e) => e.toString().trim().toLowerCase())
                .where((e) => e.isNotEmpty)
                .toList(),
            energy: ((item['e'] as num?)?.toDouble() ?? 0.5).clamp(0.0, 1.0),
            moods: (item['m'] as List? ?? const [])
                .map((e) => e.toString().trim().toLowerCase())
                .where((e) => e.isNotEmpty)
                .toList(),
            vibe: (item['v'] as String? ?? '').trim(),
            analyzedAt: now,
          );
        }
        if (updates.isNotEmpty) {
          await _store.saveSongTags(updates);
          newlyTagged += updates.length;
        }
      }

      onProgress?.call(end, totalPending);
    }

    return newlyTagged;
  }

  Future<String> _generateWithRateLimitRetry({
    required AiClient client,
    required String userPrompt,
    bool Function()? isCancelled,
  }) async {
    const maxAttempts = 4;
    for (var attempt = 1; attempt <= maxAttempts; attempt++) {
      try {
        return await client.generateText(
          systemPrompt: _systemPrompt,
          userPrompt: userPrompt,
          temperature: 0.15,
          maxTokens: 2048,
        );
      } on AiClientException catch (e) {
        if (e.statusCode != 429 ||
            attempt == maxAttempts ||
            isCancelled?.call() == true) {
          rethrow;
        }
        final waitSec = _parseRetryAfterSeconds(e.message);
        await Future<void>.delayed(Duration(seconds: waitSec.clamp(2, 75)));
      }
    }
    throw const AiClientException('Rate limit retry exhausted.');
  }
}

int _parseRetryAfterSeconds(String message) {
  final minSec = RegExp(
    r'try again in\s+(\d+)m(\d+(?:\.\d+)?)s',
    caseSensitive: false,
  ).firstMatch(message);
  if (minSec != null) {
    final mins = int.tryParse(minSec.group(1)!) ?? 0;
    final secs = double.tryParse(minSec.group(2)!)?.ceil() ?? 0;
    return mins * 60 + secs + 1;
  }
  final secOnly = RegExp(
    r'try again in\s+(\d+(?:\.\d+)?)s',
    caseSensitive: false,
  ).firstMatch(message);
  if (secOnly != null) {
    return (double.tryParse(secOnly.group(1)!)?.ceil() ?? 15) + 1;
  }
  return 18;
}

String _clean(String? value) {
  if (value == null || value.trim().isEmpty) return '?';
  return value.replaceAll('"', "'").replaceAll('\n', ' ').trim();
}
