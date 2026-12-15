import 'package:flutter/foundation.dart';
import 'package:looper_player/core/services/storage/local_json_store.dart';
import 'package:looper_player/features/library/domain/models/models.dart';
import 'package:looper_player/features/online/data/parsers.dart';
import 'package:looper_player/features/online/data/taste_profile_engine.dart';
import 'package:looper_player/features/online/data/taste_profile_store.dart';

/// What the user said about songs (interested, not interested, dislike) and
/// the artists they blocked. Filters recommendations, auto-queue and feeds,
/// and teaches the taste profile.
abstract final class NotInterestedStore {
  static const _key = 'not_interested';

  /// By song path (`yt:<id>` or a local file).
  static Map<String, TasteFeedback> _songs = {};
  static Set<String> _blockedArtists = {};
  static bool _loaded = false;

  static Future<void> load() async {
    if (_loaded) return;
    final raw = await LocalJsonStore.read(_key);
    if (raw is Map) {
      _songs = {
        // Saved before songs had a kind: hidden, but too little is known
        // about them to teach the profile anything.
        for (final id in (raw['songs'] as List? ?? const []))
          if (id is String && id.trim().isNotEmpty)
            'yt:${id.trim()}': TasteFeedback(
              path: 'yt:${id.trim()}',
              kind: SongFeedback.notInterested,
              title: '',
              at: DateTime.fromMillisecondsSinceEpoch(0),
            ),
        for (final j in (raw['feedback'] as List? ?? const []))
          if (j is Map)
            if (TasteFeedback.fromJson(j.cast<String, dynamic>()) case final f?)
              f.path: f,
      };
      _blockedArtists = {
        for (final a in (raw['artists'] as List? ?? const []))
          if (a is String && a.trim().isNotEmpty) a.trim().toLowerCase(),
      };
    }
    _loaded = true;
  }

  /// Newest first.
  static List<TasteFeedback> get feedback =>
      _songs.values.toList()..sort((a, b) => b.at.compareTo(a.at));

  static Set<String> get hiddenSongIds => {
    for (final f in _songs.values)
      if (f.kind.hides && f.path.startsWith('yt:')) f.path.substring(3),
  };
  static Set<String> get blockedArtists => Set.unmodifiable(_blockedArtists);

  static SongFeedback? kindOf(String path) => _songs[path]?.kind;

  /// Sets what the user thinks of [song]; null takes it back.
  static Future<void> rate(Song song, SongFeedback? kind) async {
    await load();
    if (kind == null) return clear(song.path);
    _songs[song.path] = TasteFeedback(
      path: song.path,
      kind: kind,
      title: song.title,
      artist: song.artist,
      genre: song.genre,
      at: DateTime.now(),
    );
    await _persist();
  }

  static Future<void> clear(String path) async {
    await load();
    if (_songs.remove(path) != null) await _persist();
  }

  static Future<void> blockArtist(String artist) async {
    await load();
    final clean = artist.trim().toLowerCase();
    if (clean.isNotEmpty && _blockedArtists.add(clean)) {
      await _persist();
    }
  }

  static Future<void> unblockArtist(String artist) async {
    await load();
    final clean = artist.trim().toLowerCase();
    if (_blockedArtists.remove(clean)) {
      await _persist();
    }
  }

  static bool isPathHidden(String path) => _songs[path]?.kind.hides ?? false;

  static bool isSongHidden(String videoId) =>
      isPathHidden('yt:${videoId.trim()}');

  /// True when [artist], or anyone credited in it ("A, B"), is blocked.
  static bool isArtistBlocked(String? artist) =>
      _blockedArtists.isNotEmpty &&
      splitArtistCredits(
        artist,
        '',
      ).any((a) => _blockedArtists.contains(a.toLowerCase()));

  static bool isBlocked(OnlineSong song) =>
      isSongHidden(song.videoId) || isArtistBlocked(song.artist);

  static List<OnlineSong> filter(Iterable<OnlineSong> songs) {
    return songs.where((s) => !isBlocked(s)).toList();
  }

  static Future<void> _persist() async {
    TasteProfileStore.invalidate();
    await LocalJsonStore.write(_key, {
      'feedback': [for (final f in _songs.values) f.toJson()],
      'artists': _blockedArtists.toList(),
    });
  }

  @visibleForTesting
  static void resetForTesting({Set<String>? songs, Set<String>? artists}) {
    _songs = {
      for (final id in songs ?? const <String>{})
        'yt:$id': TasteFeedback(
          path: 'yt:$id',
          kind: SongFeedback.notInterested,
          title: '',
          at: DateTime.fromMillisecondsSinceEpoch(0),
        ),
    };
    _blockedArtists = artists != null
        ? {for (final a in artists) a.trim().toLowerCase()}
        : {};
    _loaded = true;
  }
}
