import 'dart:math';

import 'package:looper_player/core/services/storage/db_service.dart';

import '../domain/ai_models.dart';
import 'ai_client.dart';
import 'ai_library_analyzer.dart';
import 'ai_response_parser.dart';
import 'ai_settings_store.dart';

/// Generates and refines offline-only queues and playlists using BYOK AI.
class AiPlaylistGenerator {
  AiPlaylistGenerator({
    AiSettingsStore? store,
    AiLibraryAnalyzer? analyzer,
  })  : _store = store ?? AiSettingsStore.instance,
        _analyzer = analyzer ?? AiLibraryAnalyzer(store: store);

  final AiSettingsStore _store;
  final AiLibraryAnalyzer _analyzer;

  static const int _maxCandidatesToLlm = 40;
  static const int _maxOnTheFlyAnalyze = 8;

  static const _selectionSystemPrompt = '''
You are an expert music curator for an offline music player.
You will receive a user request, optional target track count, and a candidate_pool of songs from the user's offline library.
Each candidate includes:
- "i": integer index (MUST be returned as-is)
- "t": title, "a": artist, "g": genre
- "sg": AI-detected subgenres, "e": energy (0.0 calm to 1.0 intense), "m": moods, "v": vibe

CRITICAL RULES:
1. Return ONLY a raw JSON object with schema:
   {"name":"Short Creative Title","indices":[0,4,2,...],"note":"1-sentence reason"}
2. NO markdown fences, NO extra text outside the JSON object.
3. STRICT MATCHING & NO PADDING:
   - If the user asks for a specific genre/subgenre (e.g., "only phonks", "only rock") or energy/mood (e.g., "energetic", "chill"), include ONLY tracks that genuinely match.
   - NEVER pad with unrelated songs just to reach target_count. If only 6 tracks match, return 6 indices.
4. For "energetic" / workout / hype requests, prefer tracks with e >= 0.68 or energetic/aggressive/driving moods.
5. Order tracks with good flow and avoid repeating the same artist back-to-back when alternatives exist.
''';

  static const _refinementSystemPrompt = '''
You are refining an existing offline music queue/playlist based on the user's follow-up instruction.
You will receive:
- The original prompt
- The current selected song indices
- The user's refinement instruction (e.g., "more aggressive", "remove slow tracks", "add 5 more phonk songs")
- The full candidate_pool from the offline library

Return ONLY a raw JSON object:
{"name":"Updated Title","indices":[...],"note":"1-sentence summary of changes"}
NO markdown fences or commentary. Never invent indices outside candidate_pool.
''';

  Future<AiGenerationResult> generate({
    required String prompt,
    required List<Song> allSongs,
    required AiOutputTarget target,
    required AiClient client,
    int? songCount,
    bool isReload = false,
  }) async {
    final offlineSongs = allSongs.where((s) => !s.isOnline).toList();
    if (offlineSongs.isEmpty) {
      throw const AiClientException(
        'Your offline library is empty. Download or scan local songs first.',
      );
    }

    // Hybrid Option A + B: analyze untagged songs on the fly (up to cap)
    // prioritizing songs whose metadata weakly or potentially matches first.
    final prioritizedForAnalysis = _prioritizeForOnTheFlyAnalysis(
      offlineSongs,
      prompt,
    );
    final analyzedNow = await _analyzer.analyzeUntaggedSongs(
      songs: prioritizedForAnalysis,
      client: client,
      maxSongsToAnalyze: _maxOnTheFlyAnalyze,
    );
    if (analyzedNow > 0) {
      // Brief pause so back-to-back tagging + curation doesn't trip TPM limits.
      await Future<void>.delayed(const Duration(milliseconds: 1200));
    }

    final tags = await _store.loadSongTags();
    final candidates = _selectCandidates(
      offlineSongs: offlineSongs,
      tags: tags,
      prompt: prompt,
      isReload: isReload,
    );

    final targetClause = songCount != null
        ? 'Up to $songCount tracks (do NOT pad with unrelated tracks if fewer match).'
        : '10-20 tracks (or fewer if strict criteria match fewer tracks).';

    String buildUserPrompt(List<Song> pool) => '''
<request>
<query>${prompt.trim()}</query>
<mode>${target.name}</mode>
<target_count>$targetClause</target_count>
${isReload ? '<variation>Pick a fresh ordering / alternative valid tracks compared to a standard run.</variation>' : ''}
</request>
<candidate_pool>
${_encodeCandidates(pool, tags)}
</candidate_pool>
''';

    var activePool = candidates;
    late String raw;
    for (var attempt = 1; attempt <= 3; attempt++) {
      try {
        raw = await client.generateText(
          systemPrompt: _selectionSystemPrompt,
          userPrompt: buildUserPrompt(activePool),
          temperature: isReload ? 0.65 : 0.25,
          maxTokens: 2048,
        );
        break;
      } on AiClientException catch (e) {
        if (e.statusCode == 413 && activePool.length > 20) {
          activePool = activePool.take((activePool.length / 2).ceil()).toList();
          continue;
        }
        if (e.statusCode == 429 && attempt < 3) {
          final waitSec = _parseRetrySeconds(e.message);
          await Future<void>.delayed(Duration(seconds: waitSec.clamp(3, 65)));
          continue;
        }
        rethrow;
      }
    }

    return _parseResult(
      raw: raw,
      candidates: activePool,
      prompt: prompt,
      target: target,
      requestedCount: songCount,
      analyzedOnTheFlyCount: analyzedNow,
    );
  }

  Future<AiGenerationResult> refine({
    required AiGenerationResult current,
    required String refinementInstruction,
    required List<Song> allSongs,
    required AiClient client,
  }) async {
    final offlineSongs = allSongs.where((s) => !s.isOnline).toList();
    final tags = await _store.loadSongTags();

    // Ensure all currently selected songs are in the candidate pool.
    final candidates = _selectCandidates(
      offlineSongs: offlineSongs,
      tags: tags,
      prompt: '${current.prompt} $refinementInstruction',
      mustInclude: current.songs,
    );

    final pathToIdx = <String, int>{
      for (var i = 0; i < candidates.length; i++) candidates[i].path: i,
    };
    final currentIndices = [
      for (final s in current.songs)
        if (pathToIdx.containsKey(s.path)) pathToIdx[s.path]!,
    ];

    final targetClause = current.requestedCount != null
        ? 'Up to ${current.requestedCount} tracks unless refinement changes count.'
        : 'Match the refinement instruction cleanly.';

    final userPrompt = '''
<refinement>
<original_query>${current.prompt}</original_query>
<current_indices>$currentIndices</current_indices>
<instruction>${refinementInstruction.trim()}</instruction>
<target_count>$targetClause</target_count>
</refinement>
<candidate_pool>
${_encodeCandidates(candidates, tags)}
</candidate_pool>
''';

    final raw = await client.generateText(
      systemPrompt: _refinementSystemPrompt,
      userPrompt: userPrompt,
      temperature: 0.25,
      maxTokens: 2048,
    );

    return _parseResult(
      raw: raw,
      candidates: candidates,
      prompt: current.prompt,
      target: current.target,
      requestedCount: current.requestedCount,
      analyzedOnTheFlyCount: 0,
    );
  }

  AiGenerationResult _parseResult({
    required String raw,
    required List<Song> candidates,
    required String prompt,
    required AiOutputTarget target,
    required int? requestedCount,
    required int analyzedOnTheFlyCount,
  }) {
    final obj = AiResponseParser.extractJsonObject(raw);
    List<dynamic>? rawIndices;
    String? name;
    String? note;

    if (obj != null) {
      rawIndices = obj['indices'] as List?;
      name = (obj['name'] as String?)?.trim();
      note = (obj['note'] as String?)?.trim();
    } else {
      rawIndices = AiResponseParser.extractJsonArray(raw);
    }

    if (rawIndices == null) {
      throw const AiClientException(
        'AI returned an unexpected format. Try again or switch to a stronger model.',
      );
    }

    final seen = <int>{};
    final selected = <Song>[];
    for (final entry in rawIndices) {
      final idx = (entry as num?)?.toInt();
      if (idx == null || idx < 0 || idx >= candidates.length) continue;
      if (seen.add(idx)) {
        selected.add(candidates[idx]);
      }
      if (requestedCount != null && selected.length >= requestedCount) {
        break;
      }
    }

    if (selected.isEmpty) {
      throw const AiClientException(
        'No offline tracks matched your request. Try analyzing your library in AI Settings or broadening the prompt.',
      );
    }

    final fallbackName = prompt.trim().isEmpty
        ? 'AI Mix'
        : prompt.trim().length > 36
            ? '${prompt.trim().substring(0, 36)}...'
            : prompt.trim();

    return AiGenerationResult(
      songs: selected,
      suggestedName: (name != null && name.isNotEmpty) ? name : fallbackName,
      target: target,
      prompt: prompt,
      requestedCount: requestedCount,
      analyzedOnTheFlyCount: analyzedOnTheFlyCount,
      note: note,
    );
  }

  List<Song> _prioritizeForOnTheFlyAnalysis(List<Song> songs, String prompt) {
    final terms = _extractQueryTerms(prompt);
    if (terms.isEmpty) return songs;
    final scored = List<Song>.from(songs);
    scored.sort((a, b) {
      final sa = _rawMetadataScore(a, terms);
      final sb = _rawMetadataScore(b, terms);
      return sb.compareTo(sa);
    });
    return scored;
  }

  List<Song> _selectCandidates({
    required List<Song> offlineSongs,
    required Map<String, SongAiTag> tags,
    required String prompt,
    List<Song> mustInclude = const [],
    bool isReload = false,
  }) {
    final terms = _extractQueryTerms(prompt);
    final wantsHighEnergy = _wantsHighEnergy(prompt);
    final wantsLowEnergy = _wantsLowEnergy(prompt);
    final rng = isReload ? Random() : null;

    final scored = <(Song song, double score)>[];
    for (final song in offlineSongs) {
      final tag = tags[song.path];
      var score = _rawMetadataScore(song, terms) * 2.0;

      if (tag != null) {
        for (final term in terms) {
          if (tag.subgenres.any((sg) => sg.contains(term) || term.contains(sg))) {
            score += 8.0;
          }
          if (tag.moods.any((m) => m.contains(term) || term.contains(m))) {
            score += 5.0;
          }
          if (tag.vibe.toLowerCase().contains(term)) {
            score += 3.0;
          }
        }
        if (wantsHighEnergy) {
          score += tag.energy >= 0.7 ? 6.0 : (tag.energy * 2.0);
        } else if (wantsLowEnergy) {
          score += tag.energy <= 0.4 ? 6.0 : ((1.0 - tag.energy) * 2.0);
        }
      }

      if (song.isFavorite) score += 0.5;
      if (rng != null) score += rng.nextDouble() * 1.5;
      scored.add((song, score));
    }

    scored.sort((a, b) => b.$2.compareTo(a.$2));

    final result = <Song>[];
    final seenPaths = <String>{};
    for (final s in mustInclude) {
      if (seenPaths.add(s.path)) result.add(s);
    }
    for (final item in scored) {
      if (result.length >= _maxCandidatesToLlm) break;
      if (seenPaths.add(item.$1.path)) result.add(item.$1);
    }
    return result;
  }

  String _encodeCandidates(List<Song> candidates, Map<String, SongAiTag> tags) {
    final buf = StringBuffer('[');
    for (var i = 0; i < candidates.length; i++) {
      final s = candidates[i];
      final tag = tags[s.path];
      if (i > 0) buf.write(',\n');
      final title = _trunc(s.title, 32);
      final artist = _trunc(s.artist ?? 'Unknown', 22);
      final genre = _trunc(s.genre ?? '?', 14);
      if (tag != null) {
        final sg = tag.subgenres.take(2).map((e) => '"${_trunc(e, 16)}"').join(',');
        final m = tag.moods.take(2).map((e) => '"${_trunc(e, 14)}"').join(',');
        final v = _trunc(tag.vibe, 22);
        buf.write(
          '{"i":$i,"t":"$title","a":"$artist","g":"$genre","sg":[$sg],"e":${tag.energy.toStringAsFixed(2)},"m":[$m],"v":"$v"}',
        );
      } else {
        buf.write('{"i":$i,"t":"$title","a":"$artist","g":"$genre"}');
      }
    }
    buf.write(']');
    return buf.toString();
  }
}

String _trunc(String s, int max) {
  final clean = s.replaceAll('"', "'").replaceAll('\n', ' ').trim();
  return clean.length <= max ? clean : clean.substring(0, max);
}

const _stopWords = {
  'a', 'an', 'the', 'of', 'for', 'to', 'and', 'or', 'with', 'only', 'make',
  'create', 'me', 'my', 'playlist', 'queue', 'songs', 'song', 'tracks',
  'music', 'vibe', 'some', 'good', 'best', 'give', 'play', 'build', 'mix',
};

List<String> _extractQueryTerms(String prompt) {
  final raw = prompt
      .toLowerCase()
      .replaceAll(RegExp(r'[^a-z0-9\s\-]'), ' ')
      .split(RegExp(r'\s+'))
      .where((w) => w.length >= 3 && !_stopWords.contains(w))
      .toList();
  // Normalize common plurals like "phonks" -> "phonk"
  return raw.map((w) => w.endsWith('s') && w.length > 4 ? w.substring(0, w.length - 1) : w).toList();
}

double _rawMetadataScore(Song song, List<String> terms) {
  if (terms.isEmpty) return 0;
  final haystack =
      '${song.title} ${song.artist ?? ''} ${song.album ?? ''} ${song.genre ?? ''} ${song.path}'
          .toLowerCase();
  var score = 0.0;
  for (final term in terms) {
    if (haystack.contains(term)) score += 3.0;
  }
  return score;
}

bool _wantsHighEnergy(String prompt) {
  final p = prompt.toLowerCase();
  return p.contains('energetic') ||
      p.contains('energy') ||
      p.contains('hype') ||
      p.contains('workout') ||
      p.contains('gym') ||
      p.contains('intense') ||
      p.contains('aggressive') ||
      p.contains('pump') ||
      p.contains('fast');
}

bool _wantsLowEnergy(String prompt) {
  final p = prompt.toLowerCase();
  return p.contains('chill') ||
      p.contains('calm') ||
      p.contains('relax') ||
      p.contains('sleep') ||
      p.contains('ambient') ||
      p.contains('slow') ||
      p.contains('study') ||
      p.contains('soft');
}

int _parseRetrySeconds(String message) {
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
