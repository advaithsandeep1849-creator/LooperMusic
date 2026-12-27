import 'package:flutter/foundation.dart';
import 'package:looper_player/core/services/storage/local_json_store.dart';
import 'package:looper_player/core/utils/logger_helper.dart';
import 'package:looper_player/features/microg/data/account_auth.dart';
import 'package:looper_player/features/online/data/online_api.dart';
import 'package:looper_player/features/online/data/parsers.dart';
import 'package:looper_player/features/online/data/taste_profile_store.dart';
import 'package:looper_player/features/online/data/taste_store.dart';

abstract final class AccountDataSync {
  static const _tag = 'AccountDataSync';
  static const accountPlaylistsCacheKey = 'online_account_playlists_v1';
  static const accountArtistsCacheKey = 'online_account_artists_v1';
  static const accountAlbumsCacheKey = 'online_account_albums_v1';
  static const accountFavoritesCacheKey = 'online_account_favorites_v1';
  static const accountHistoryCacheKey = 'online_account_history_v1';
  static const searchClearedCacheKey = 'online_account_search_cleared_v1';

  /// Bumped whenever account caches change (full sync or optimistic local edit).
  static final revision = ValueNotifier<int>(0);

  static bool _syncing = false;

  /// Whether the most recent [sync] changed any cached account list.
  static bool lastSyncChanged = false;

  static bool _jsonEqual(dynamic a, dynamic b) {
    if (identical(a, b) || a == b) return true;
    if (a is List && b is List) {
      if (a.length != b.length) return false;
      for (var i = 0; i < a.length; i++) {
        if (!_jsonEqual(a[i], b[i])) return false;
      }
      return true;
    }
    if (a is Map && b is Map) {
      if (a.length != b.length) return false;
      for (final entry in a.entries) {
        if (!b.containsKey(entry.key) ||
            !_jsonEqual(entry.value, b[entry.key])) {
          return false;
        }
      }
      return true;
    }
    return false;
  }

  static Future<bool> _writeIfChanged(String key, List<dynamic> data) async {
    if (data.isEmpty) return false;
    final prev = await LocalJsonStore.read(key);
    if (_jsonEqual(prev, data)) return false;
    await LocalJsonStore.write(key, data);
    return true;
  }

  /// Fetches real user account data from YouTube Music when signed in:
  /// - Subscribed / followed artists (`FEmusic_library_corpus_artists`)
  /// - User and saved playlists (`FEmusic_liked_playlists`)
  /// - Saved albums (`FEmusic_liked_albums`)
  /// - Liked music / favorites (`FEmusic_liked_videos` or `LM`)
  /// - History (`FEmusic_history`)
  ///
  /// Returns the synced account artists so recommendations and taste can be
  /// updated by the caller.
  /// Pages per library list (~100 rows each, paced by [OnlineApi.listItems]).
  static const _pages = 30;

  static Future<OnlineShelf> _likedMusic() async {
    final page = await OnlineApi.page('VLLM', automatic: true);
    if (page.songs.isEmpty) throw StateError('Liked Music came back empty');
    return OnlineShelf('Liked Music', songs: page.songs);
  }

  static Future<List<TasteArtist>> sync({bool force = false}) async {
    final auth = await AccountAuth.instance.headers();
    if (auth.isEmpty) return const [];
    if (_syncing) return const [];
    _syncing = true;

    try {
      final results = await Future.wait([
        OnlineApi.listItems(
          'FEmusic_library_corpus_artists',
          'Artists',
          pages: _pages,
          automatic: true,
        ).catchError((_) => const OnlineShelf('Artists')),
        OnlineApi.listItems(
          'FEmusic_liked_playlists',
          'Playlists',
          pages: _pages,
          automatic: true,
        ).catchError((_) => const OnlineShelf('Playlists')),
        OnlineApi.listItems(
          'FEmusic_liked_albums',
          'Albums',
          pages: _pages,
          automatic: true,
        ).catchError((_) => const OnlineShelf('Albums')),
        // The Liked Music playlist is the list (and count) YouTube Music
        // shows; the library's liked-songs page leaves some out.
        _likedMusic().catchError(
          (_) => OnlineApi.listItems(
            'FEmusic_liked_videos',
            'Liked Music',
            pages: _pages,
            automatic: true,
          ).catchError((_) => const OnlineShelf('Liked Music')),
        ),
        OnlineApi.listItems(
          'FEmusic_history',
          'History',
          pages: _pages,
          automatic: true,
        ).catchError((_) => const OnlineShelf('History')),
      ]);

      final artistsShelf = results[0];
      final playlistsShelf = results[1];
      final albumsShelf = results[2];
      final favoritesShelf = results[3];
      final historyShelf = results[4];

      // Cache account collections only when changed so cold launches don't
      // trigger redundant provider reloads and UI flashes.
      var changed = false;
      if (await _writeIfChanged(accountPlaylistsCacheKey, [
        for (final c in playlistsShelf.collections) c.toJson(),
      ])) {
        changed = true;
      }
      if (await _writeIfChanged(accountArtistsCacheKey, [
        for (final c in artistsShelf.collections) c.toJson(),
      ])) {
        changed = true;
      }
      if (await _writeIfChanged(accountAlbumsCacheKey, [
        for (final c in albumsShelf.collections) c.toJson(),
      ])) {
        changed = true;
      }
      if (await _writeIfChanged(accountFavoritesCacheKey, [
        for (final s in favoritesShelf.songs) s.toJson(),
      ])) {
        changed = true;
      }
      if (await _writeIfChanged(accountHistoryCacheKey, [
        for (final s in historyShelf.songs) s.toJson(),
      ])) {
        changed = true;
      }

      lastSyncChanged = changed;
      if (changed) revision.value++;

      if (artistsShelf.collections.isNotEmpty) {
        return [
          for (final c in artistsShelf.collections)
            TasteArtist(c.title, browseId: c.browseId, thumbnail: c.thumbnail),
        ];
      }
      return const [];
    } catch (e) {
      LoggerHelper.write('$_tag: sync failed', e);
      return const [];
    } finally {
      _syncing = false;
    }
  }

  static Future<void> noteFavorite(
    String videoId,
    bool liked, {
    OnlineSong? song,
  }) async {
    final current = await getAccountFavorites();
    final filtered = current.where((s) => s.videoId != videoId).toList();
    if (liked) {
      final existing = current.where((s) => s.videoId == videoId).firstOrNull;
      final item = song ?? existing;
      if (item != null) {
        filtered.insert(0, item);
      }
    }
    await LocalJsonStore.write(accountFavoritesCacheKey, [
      for (final s in filtered) s.toJson(),
    ]);
    TasteProfileStore.invalidate();
    revision.value++;
  }

  static Future<void> noteArtistSubscription(
    OnlineCollection artist,
    bool subscribed,
  ) async {
    final current = await getAccountArtists();
    final filtered = current
        .where(
          (a) =>
              a.browseId != artist.browseId &&
              a.title.toLowerCase() != artist.title.toLowerCase(),
        )
        .toList();
    if (subscribed) {
      filtered.insert(0, artist.copyWith(kind: CollectionKind.artist));
    }
    await LocalJsonStore.write(accountArtistsCacheKey, [
      for (final c in filtered) c.toJson(),
    ]);
    TasteProfileStore.invalidate();
    revision.value++;
  }

  static Future<void> noteAlbumSaved(OnlineCollection album, bool saved) async {
    final current = await getAccountAlbums();
    final filtered = current
        .where(
          (a) =>
              a.browseId != album.browseId &&
              (album.playlistId == null || a.playlistId != album.playlistId),
        )
        .toList();
    if (saved) {
      filtered.insert(0, album.copyWith(kind: CollectionKind.album));
    }
    await LocalJsonStore.write(accountAlbumsCacheKey, [
      for (final c in filtered) c.toJson(),
    ]);
    TasteProfileStore.invalidate();
    revision.value++;
  }

  static Future<void> notePlaylistSaved(
    OnlineCollection playlist,
    bool saved,
  ) async {
    final current = await getAccountPlaylists();
    final normId = playlist.browseId.startsWith('VL')
        ? playlist.browseId
        : 'VL${playlist.browseId}';
    final filtered = current
        .where((p) => p.browseId != playlist.browseId && p.browseId != normId)
        .toList();
    if (saved) {
      filtered.insert(
        0,
        playlist.copyWith(browseId: normId, kind: CollectionKind.playlist),
      );
    }
    await LocalJsonStore.write(accountPlaylistsCacheKey, [
      for (final c in filtered) c.toJson(),
    ]);
    TasteProfileStore.invalidate();
    revision.value++;
  }

  static Future<void> notePlaylistCreated(OnlineCollection playlist) =>
      notePlaylistSaved(playlist.copyWith(isOwned: true), true);

  static Future<void> notePlaylistRenamed(
    String playlistId,
    String title,
  ) async {
    final raw = playlistId.startsWith('VL')
        ? playlistId.substring(2)
        : playlistId;
    final vl = 'VL$raw';
    final current = await getAccountPlaylists();
    final updated = [
      for (final p in current)
        if (p.browseId == playlistId ||
            p.browseId == raw ||
            p.browseId == vl ||
            p.playlistId == raw)
          p.copyWith(title: title)
        else
          p,
    ];
    await LocalJsonStore.write(accountPlaylistsCacheKey, [
      for (final c in updated) c.toJson(),
    ]);
    revision.value++;
  }

  static Future<void> notePlaylistRemoved(String playlistId) async {
    final raw = playlistId.startsWith('VL')
        ? playlistId.substring(2)
        : playlistId;
    final vl = 'VL$raw';
    final current = await getAccountPlaylists();
    final filtered = current
        .where(
          (p) =>
              p.browseId != playlistId &&
              p.browseId != raw &&
              p.browseId != vl &&
              p.playlistId != raw,
        )
        .toList();
    await LocalJsonStore.write(accountPlaylistsCacheKey, [
      for (final c in filtered) c.toJson(),
    ]);
    revision.value++;
  }

  static Future<void> removeHistoryItem(String videoId) async {
    final current = await getAccountHistory();
    final filtered = current.where((s) => s.videoId != videoId).toList();
    await LocalJsonStore.write(accountHistoryCacheKey, [
      for (final s in filtered) s.toJson(),
    ]);
    TasteProfileStore.invalidate();
    revision.value++;
  }

  static Future<List<OnlineCollection>> getAccountPlaylists() async {
    final raw = await LocalJsonStore.read(accountPlaylistsCacheKey);
    if (raw is! List) return const [];
    return [for (final j in raw) ?OnlineCollection.fromJson(j)];
  }

  static Future<List<OnlineCollection>> getAccountArtists() async {
    final raw = await LocalJsonStore.read(accountArtistsCacheKey);
    if (raw is! List) return const [];
    return [for (final j in raw) ?OnlineCollection.fromJson(j)];
  }

  static Future<List<OnlineCollection>> getAccountAlbums() async {
    final raw = await LocalJsonStore.read(accountAlbumsCacheKey);
    if (raw is! List) return const [];
    return [for (final j in raw) ?OnlineCollection.fromJson(j)];
  }

  static Future<List<OnlineSong>> getAccountFavorites() async {
    final raw = await LocalJsonStore.read(accountFavoritesCacheKey);
    if (raw is! List) return const [];
    return [for (final j in raw) ?OnlineSong.fromJson(j)];
  }

  static Future<List<OnlineSong>> getAccountHistory() async {
    final raw = await LocalJsonStore.read(accountHistoryCacheKey);
    if (raw is! List) return const [];
    return [for (final j in raw) ?OnlineSong.fromJson(j)];
  }

  /// Clears account data caches when signed out.
  static Future<void> clear() async {
    await LocalJsonStore.delete(accountPlaylistsCacheKey);
    await LocalJsonStore.delete(accountArtistsCacheKey);
    await LocalJsonStore.delete(accountAlbumsCacheKey);
    await LocalJsonStore.delete(accountFavoritesCacheKey);
    await LocalJsonStore.delete(accountHistoryCacheKey);
    await LocalJsonStore.delete(searchClearedCacheKey);
    revision.value++;
  }
}
