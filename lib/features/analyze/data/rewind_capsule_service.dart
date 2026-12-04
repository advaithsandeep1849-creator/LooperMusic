import 'dart:convert';
import 'dart:io';

import 'package:isar_community/isar.dart';
import 'package:looper_player/core/services/storage/db_service.dart';
import 'package:looper_player/features/ai/data/ai_client.dart';
import 'package:looper_player/features/ai/data/ai_response_parser.dart';
import 'package:looper_player/features/ai/data/ai_settings_store.dart';
import 'package:path_provider/path_provider.dart';

import '../domain/rewind_capsule_models.dart';

class RewindCapsuleService {
  RewindCapsuleService({
    AiSettingsStore? aiStore,
    Future<Directory> Function()? supportDirProvider,
  })  : _aiStore = aiStore ?? AiSettingsStore.instance,
        _supportDirProvider =
            supportDirProvider ?? getApplicationSupportDirectory;

  final AiSettingsStore _aiStore;
  final Future<Directory> Function() _supportDirProvider;

  static List<RewindPeriod> availablePeriods(List<PlayEvent> events) {
    if (events.isEmpty) {
      final now = DateTime.now();
      return [
        RewindPeriod(
          type: RewindPeriodType.monthly,
          year: now.year,
          month: now.month,
        ),
        RewindPeriod(type: RewindPeriodType.yearly, year: now.year),
      ];
    }

    final months = <(int, int)>{};
    final years = <int>{};
    for (final e in events) {
      months.add((e.playedAt.year, e.playedAt.month));
      years.add(e.playedAt.year);
    }

    final sortedMonths = months.toList()
      ..sort((a, b) {
        final y = b.$1.compareTo(a.$1);
        return y != 0 ? y : b.$2.compareTo(a.$2);
      });
    final sortedYears = years.toList()..sort((a, b) => b.compareTo(a));

    return [
      for (final m in sortedMonths)
        RewindPeriod(type: RewindPeriodType.monthly, year: m.$1, month: m.$2),
      for (final y in sortedYears)
        RewindPeriod(type: RewindPeriodType.yearly, year: y),
    ];
  }

  static bool isMessyMetadata(Song song) {
    if (song.isOnline) return false;
    final artist = (song.artist ?? '').trim().toLowerCase();
    final title = song.title.trim().toLowerCase();

    final badArtist = artist.isEmpty ||
        artist == 'unknown' ||
        artist == 'unknown artist' ||
        artist == '<unknown>' ||
        artist == 'various artists' ||
        artist == 'va' ||
        artist.startsWith('unknown');

    final badTitle = RegExp(
      r'(official\s*(music\s*)?video|lyrics?\s*video|320\s*kbps|128\s*kbps|mp3|flac|\.mp3|\.flac|^track\s*\d+|^aud[-_]|^whatsapp)',
      caseSensitive: false,
    ).hasMatch(title) ||
        (title.contains('_') && !title.contains(' '));

    return badArtist || badTitle;
  }

  Future<File> _cleanedCacheFile() async {
    final dir = await _supportDirProvider();
    return File(
      '${dir.path}${Platform.pathSeparator}ai_cleaned_metadata.json',
    );
  }

  Future<Map<String, ({String title, String artist})>> _loadCleanedCache() async {
    try {
      final file = await _cleanedCacheFile();
      if (!await file.exists()) return {};
      final raw = await file.readAsString();
      if (raw.trim().isEmpty) return {};
      final decoded = jsonDecode(raw) as Map<String, dynamic>;
      final result = <String, ({String title, String artist})>{};
      for (final entry in decoded.entries) {
        if (entry.value is Map) {
          final m = entry.value as Map;
          final t = (m['title'] as String? ?? '').trim();
          final a = (m['artist'] as String? ?? '').trim();
          if (t.isNotEmpty && a.isNotEmpty) {
            result[entry.key] = (title: t, artist: a);
          }
        }
      }
      return result;
    } catch (_) {
      return {};
    }
  }

  Future<void> _saveCleanedCache(
    Map<String, ({String title, String artist})> cache,
  ) async {
    final file = await _cleanedCacheFile();
    if (!await file.parent.exists()) {
      await file.parent.create(recursive: true);
    }
    final payload = {
      for (final e in cache.entries)
        e.key: {'title': e.value.title, 'artist': e.value.artist},
    };
    await file.writeAsString(jsonEncode(payload));
  }

  Future<RewindCapsuleData> buildCapsule({
    required RewindPeriod period,
    required List<PlayEvent> events,
    required List<Song> songs,
    AiClient? aiClient,
  }) async {
    final start = period.start;
    final end = period.end;
    final periodEvents = events
        .where((e) => !e.playedAt.isBefore(start) && e.playedAt.isBefore(end))
        .toList();

    final songByPath = {for (final s in songs) s.path: s};
    final songCounts = <String, int>{};
    final songMs = <String, int>{};
    var totalMs = 0;

    final dayPartMs = <String, int>{
      'Morning': 0,
      'Afternoon': 0,
      'Evening': 0,
      'Night': 0,
    };
    final activeDays = <DateTime>{};

    for (final e in periodEvents) {
      final ms = e.listenedMs > 0 ? e.listenedMs : (e.durationMs ?? 0);
      totalMs += ms;
      songCounts[e.songPath] = (songCounts[e.songPath] ?? 0) + 1;
      songMs[e.songPath] = (songMs[e.songPath] ?? 0) + ms;

      final h = e.playedAt.hour;
      final part = (h >= 5 && h <= 10)
          ? 'Morning'
          : (h >= 11 && h <= 16)
              ? 'Afternoon'
              : (h >= 17 && h <= 22)
                  ? 'Evening'
                  : 'Night';
      dayPartMs[part] = (dayPartMs[part] ?? 0) + ms;
      activeDays.add(
        DateTime(e.playedAt.year, e.playedAt.month, e.playedAt.day),
      );
    }

    // Identify messy metadata in played songs using cache + BYOK AI.
    final cleanedCache = await _loadCleanedCache();
    final playedSongs = [
      for (final path in songCounts.keys)
        if (songByPath[path] != null) songByPath[path]!,
    ]..sort((a, b) => (songMs[b.path] ?? 0).compareTo(songMs[a.path] ?? 0));

    var usedAi = false;
    if (aiClient != null) {
      final uncachedMessy = playedSongs
          .where((s) => isMessyMetadata(s) && !cleanedCache.containsKey(s.path))
          .take(20)
          .toList();
      if (uncachedMessy.isNotEmpty) {
        try {
          final identified = await _identifyMessySongs(uncachedMessy, aiClient);
          if (identified.isNotEmpty) {
            cleanedCache.addAll(identified);
            await _saveCleanedCache(cleanedCache);
            usedAi = true;
          }
        } catch (_) {
          // Non-fatal: fall back to original tags if AI cleanup fails.
        }
      }
    }

    final suggestions = <CleanedTrackSuggestion>[];
    for (final s in playedSongs) {
      final cleaned = cleanedCache[s.path];
      if (cleaned == null) continue;
      final origArtist = (s.artist ?? '').trim();
      final differs = cleaned.title.toLowerCase() != s.title.trim().toLowerCase() ||
          cleaned.artist.toLowerCase() != origArtist.toLowerCase();
      if (differs) {
        suggestions.add(
          CleanedTrackSuggestion(
            songPath: s.path,
            originalTitle: s.title,
            originalArtist: s.artist,
            cleanedTitle: cleaned.title,
            cleanedArtist: cleaned.artist,
          ),
        );
      }
    }

    // Aggregate top songs, artists, and genres using cleaned metadata.
    final topSongs = <RewindTopSong>[];
    final artistCounts = <String, int>{};
    final artistMs = <String, int>{};
    final artistArt = <String, String?>{};
    final genreCounts = <String, int>{};
    final aiTags = await _aiStore.loadSongTags();

    for (final path in songCounts.keys) {
      final song = songByPath[path];
      if (song == null) continue;
      final cleaned = cleanedCache[path];
      final dispTitle = cleaned?.title ?? song.title;
      final dispArtist = cleaned?.artist ??
          ((song.artist?.trim().isNotEmpty ?? false)
              ? song.artist!.trim()
              : 'Unknown Artist');
      final count = songCounts[path] ?? 0;
      final ms = songMs[path] ?? 0;

      topSongs.add(
        RewindTopSong(
          song: song,
          displayTitle: dispTitle,
          displayArtist: dispArtist,
          playCount: count,
          listened: Duration(milliseconds: ms),
        ),
      );

      if (dispArtist.toLowerCase() != 'unknown artist') {
        artistCounts[dispArtist] = (artistCounts[dispArtist] ?? 0) + count;
        artistMs[dispArtist] = (artistMs[dispArtist] ?? 0) + ms;
        artistArt[dispArtist] ??= song.artPath;
      }

      final tag = aiTags[path];
      if (tag != null && tag.subgenres.isNotEmpty) {
        final sg = _titleCase(tag.subgenres.first);
        genreCounts[sg] = (genreCounts[sg] ?? 0) + count;
      } else if (song.genre != null && song.genre!.trim().isNotEmpty) {
        final g = song.genre!.trim();
        genreCounts[g] = (genreCounts[g] ?? 0) + count;
      }
    }

    topSongs.sort((a, b) {
      final byMs = b.listened.compareTo(a.listened);
      return byMs != 0 ? byMs : b.playCount.compareTo(a.playCount);
    });

    final topArtists = [
      for (final entry in artistMs.entries)
        RewindTopArtist(
          artist: entry.key,
          playCount: artistCounts[entry.key] ?? 0,
          listened: Duration(milliseconds: entry.value),
          artPath: artistArt[entry.key],
        ),
    ]..sort((a, b) => b.listened.compareTo(a.listened));

    final topGenres = [
      for (final entry in genreCounts.entries)
        (genre: entry.key, count: entry.value),
    ]..sort((a, b) => b.count.compareTo(a.count));

    final peakDayPart = dayPartMs.entries
        .reduce((a, b) => a.value >= b.value ? a : b)
        .key;

    final totalDuration = Duration(milliseconds: totalMs);
    final benchmark = GlobalBenchmarkResult.compute(
      totalListeningTime: totalDuration,
      periodType: period.type,
      topArtistDuration: topArtists.isNotEmpty ? topArtists.first.listened : null,
    );

    String? personalityTitle;
    String? personalityBlurb;
    if (aiClient != null && topSongs.isNotEmpty) {
      try {
        final persona = await _generatePersonality(
          period: period,
          totalDuration: totalDuration,
          peakDayPart: peakDayPart,
          topArtists: topArtists.take(5).toList(),
          topSongs: topSongs.take(5).toList(),
          topGenres: topGenres.take(4).toList(),
          aiClient: aiClient,
        );
        personalityTitle = persona.$1;
        personalityBlurb = persona.$2;
        usedAi = true;
      } catch (_) {
        // Non-fatal: fallback blurb rendered in UI.
      }
    }

    return RewindCapsuleData(
      period: period,
      totalListeningTime: totalDuration,
      totalPlays: periodEvents.length,
      uniqueSongs: topSongs.length,
      uniqueArtists: topArtists.length,
      longestStreakDays: _computeLongestStreak(activeDays),
      peakDayPart: peakDayPart,
      topSongs: topSongs.take(10).toList(),
      topArtists: topArtists.take(5).toList(),
      topGenres: topGenres.take(5).toList(),
      globalBenchmark: benchmark,
      aiPersonalityTitle: personalityTitle,
      aiPersonalityBlurb: personalityBlurb,
      cleanedSuggestions: suggestions,
      usedAi: usedAi,
    );
  }

  Future<Map<String, ({String title, String artist})>> _identifyMessySongs(
    List<Song> messySongs,
    AiClient client,
  ) async {
    const sys = '''
You clean up messy offline music filenames and broken MP3/FLAC tags.
Given a list of songs with noisy titles/artists/filenames, return ONLY a raw JSON array:
[{"i":0,"title":"Real Song Title","artist":"Real Artist Name"}]
Strip garbage like "(Official Video)", "[320kbps]", "Unknown Artist", underscores, or track numbers.
If you genuinely cannot tell the artist, omit that item instead of guessing "Unknown".
''';
    final buf = StringBuffer('Identify these tracks:\n');
    for (var i = 0; i < messySongs.length; i++) {
      final s = messySongs[i];
      final file = s.path.split(RegExp(r'[/\\]')).last;
      buf.writeln(
        '$i | title="${s.title}" | artist="${s.artist ?? '?'}" | album="${s.album ?? '?'}" | file="$file"',
      );
    }
    final raw = await client.generateText(
      systemPrompt: sys,
      userPrompt: buf.toString(),
      temperature: 0.1,
      maxTokens: 1024,
    );
    final arr = AiResponseParser.extractJsonArray(raw);
    if (arr == null) return {};
    final out = <String, ({String title, String artist})>{};
    for (final item in arr) {
      if (item is! Map) continue;
      final idx = (item['i'] as num?)?.toInt();
      if (idx == null || idx < 0 || idx >= messySongs.length) continue;
      final t = (item['title'] as String? ?? '').trim();
      final a = (item['artist'] as String? ?? '').trim();
      if (t.isNotEmpty && a.isNotEmpty && a.toLowerCase() != 'unknown') {
        out[messySongs[idx].path] = (title: t, artist: a);
      }
    }
    return out;
  }

  Future<(String?, String?)> _generatePersonality({
    required RewindPeriod period,
    required Duration totalDuration,
    required String peakDayPart,
    required List<RewindTopArtist> topArtists,
    required List<RewindTopSong> topSongs,
    required List<({String genre, int count})> topGenres,
    required AiClient aiClient,
  }) async {
    const sys = '''
You write a fun, punchy Spotify-Wrapped style listening persona for a music app.
Return ONLY a raw JSON object:
{"title":"2-4 Word Archetype","blurb":"2 concise sentences describing their listening vibe."}
No markdown fences.
''';
    final user = '''
Period: ${period.label}
Hours: ${(totalDuration.inMinutes / 60.0).toStringAsFixed(1)}h
Peak time: $peakDayPart
Top artists: ${topArtists.map((a) => a.artist).join(', ')}
Top songs: ${topSongs.map((s) => '${s.displayTitle} - ${s.displayArtist}').join(', ')}
Top genres: ${topGenres.map((g) => g.genre).join(', ')}
''';
    final raw = await aiClient.generateText(
      systemPrompt: sys,
      userPrompt: user,
      temperature: 0.65,
      maxTokens: 256,
    );
    final obj = AiResponseParser.extractJsonObject(raw);
    return (
      (obj?['title'] as String?)?.trim(),
      (obj?['blurb'] as String?)?.trim(),
    );
  }

  /// Persists approved AI-cleaned title/artist metadata directly into Isar
  /// [Song] records so future recaps & AI mixes don't need to re-identify them.
  Future<int> saveCleanedMetadataToLibrary(
    List<CleanedTrackSuggestion> suggestions,
  ) async {
    if (suggestions.isEmpty) return 0;
    final isar = DbService.isar;
    var updated = 0;
    await isar.writeTxn(() async {
      for (final item in suggestions) {
        final song = await isar.songs
            .where()
            .pathEqualTo(item.songPath)
            .findFirst();
        if (song == null) continue;
        song
          ..title = item.cleanedTitle
          ..artist = item.cleanedArtist;
        await isar.songs.put(song);
        updated++;
      }
    });
    return updated;
  }

  static int _computeLongestStreak(Set<DateTime> activeDays) {
    if (activeDays.isEmpty) return 0;
    final sorted = activeDays.toList()..sort();
    var best = 1;
    var current = 1;
    for (var i = 1; i < sorted.length; i++) {
      final diff = sorted[i].difference(sorted[i - 1]).inDays;
      if (diff == 1) {
        current++;
        if (current > best) best = current;
      } else if (diff > 1) {
        current = 1;
      }
    }
    return best;
  }

  static String _titleCase(String s) {
    if (s.isEmpty) return s;
    return s
        .split(' ')
        .where((w) => w.isNotEmpty)
        .map((w) => '${w[0].toUpperCase()}${w.substring(1)}')
        .join(' ');
  }
}
