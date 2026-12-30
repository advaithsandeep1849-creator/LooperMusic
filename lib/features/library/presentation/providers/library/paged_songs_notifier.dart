import 'dart:async';
import 'dart:math' as math;

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:isar_community/isar.dart';
import 'package:looper_player/core/services/storage/db_service.dart';
import 'package:looper_player/core/utils/path_helpers.dart';
import 'package:looper_player/features/connect/connect_playback_protocol.dart';
import 'package:looper_player/features/connect/connect_runtime.dart';
import 'package:looper_player/features/library/domain/song_full_plays.dart';
import 'package:looper_player/features/library/presentation/providers/library/library_notifier.dart';
import 'package:looper_player/features/online/data/account_data_sync.dart';
import 'package:looper_player/features/online/data/online_downloader.dart';
import 'package:looper_player/features/online/data/parsers.dart';
import 'package:looper_player/features/online/presentation/online_providers.dart';

enum PagedQueryKind { favorites, history, downloads }

/// A stand-in "date added" for an account like: older than anything saved on
/// this phone, newer likes later. [fromOldest] counts from the oldest like, so
/// a new like doesn't shift the others.
DateTime accountLikeDate(int fromOldest) =>
    DateTime.fromMillisecondsSinceEpoch(fromOldest * 1000);

/// Which songs Favorites / History show, like the playlist screen's chips.
enum SongSource { all, onDevice, youtube }

class PagedSongs {
  final List<Song> items;
  final int total;
  final bool loadingMore;

  /// Summed duration of all [total] songs, in milliseconds.
  final int totalMs;

  /// Favorites / History show one page at a time; downloads scroll on.
  final int page;
  final SongSource source;

  /// Only what was played together with this paired device; null for all.
  final String? deviceId;

  /// Songs left out of that: only the other device has them, and it isn't
  /// linked to stream them from.
  final int unplayable;

  const PagedSongs({
    required this.items,
    required this.total,
    this.loadingMore = false,
    this.totalMs = 0,
    this.page = 0,
    this.source = SongSource.all,
    this.deviceId,
    this.unplayable = 0,
  });

  int get pageCount => (total / PagedSongsNotifier.pageSize).ceil();

  PagedSongs copyWith({List<Song>? items, int? total, bool? loadingMore}) =>
      PagedSongs(
        items: items ?? this.items,
        total: total ?? this.total,
        loadingMore: loadingMore ?? this.loadingMore,
        totalMs: totalMs,
        page: page,
        source: source,
        deviceId: deviceId,
        unplayable: unplayable,
      );
}

final pagedSongsProvider =
    AsyncNotifierProvider.family<
      PagedSongsNotifier,
      PagedSongs,
      PagedQueryKind
    >(PagedSongsNotifier.new);

class PagedSongsNotifier extends AsyncNotifier<PagedSongs> {
  PagedSongsNotifier(this.kind);
  final PagedQueryKind kind;

  static const int pageSize = 100;
  StreamSubscription? _sub;
  Timer? _debounce;
  bool _disposed = false;
  List<String> _downloadDirs = const [];
  SongSource _source = SongSource.all;
  int _page = 0;
  String? _deviceId;

  bool get _paged => kind != PagedQueryKind.downloads;

  QueryBuilder<Song, Song, QAfterFilterCondition> _filterQuery({
    String? search,
  }) {
    var q = switch (kind) {
      PagedQueryKind.favorites =>
        DbService.isar.songs.filter().isFavoriteEqualTo(true),
      PagedQueryKind.history =>
        DbService.isar.songs.filter().lastPlayedIsNotNull(),
      // Files inside a folder downloads went to (never a guess by name).
      PagedQueryKind.downloads => DbService.isar.songs.filter().anyOf(
        _downloadDirs.isEmpty ? const ['\u0000none'] : _downloadDirs,
        (q, dir) => q.pathStartsWith(folderPathPrefix(dir)),
      ),
    };
    q = switch (_source) {
      SongSource.all => q,
      SongSource.onDevice =>
        q.and().not().pathStartsWith('yt:').and().not().pathStartsWith('src:'),
      SongSource.youtube => q.and().pathStartsWith('yt:'),
    };
    if (search != null && search.trim().isNotEmpty) {
      final term = search.trim();
      q = q.and().group(
        (g) => g
            .titleContains(term, caseSensitive: false)
            .or()
            .artistContains(term, caseSensitive: false),
      );
    }
    return q;
  }

  bool get _usesLibrarySort =>
      kind == PagedQueryKind.favorites || kind == PagedQueryKind.downloads;

  QueryBuilder<Song, Song, QAfterSortBy> _sortedQuery({String? search}) {
    final filtered = _filterQuery(search: search);
    if (!_usesLibrarySort) {
      return filtered.sortByLastPlayedDesc();
    }
    final lib = ref.read(libraryProvider);
    final isAsc = lib.isAscending;
    return switch (lib.sortStrategy) {
      SongSortStrategy.title =>
        isAsc ? filtered.sortByTitle() : filtered.sortByTitleDesc(),
      SongSortStrategy.artist =>
        isAsc
            ? filtered.sortByArtist().thenByTitle()
            : filtered.sortByArtistDesc().thenByTitle(),
      SongSortStrategy.album =>
        isAsc
            ? filtered.sortByAlbum().thenByTrackNumber()
            : filtered.sortByAlbumDesc().thenByTrackNumber(),
      SongSortStrategy.duration =>
        isAsc ? filtered.sortByDuration() : filtered.sortByDurationDesc(),
      SongSortStrategy.year =>
        isAsc ? filtered.sortByYear() : filtered.sortByYearDesc(),
      SongSortStrategy.playCount =>
        isAsc ? filtered.sortByPlayCount() : filtered.sortByPlayCountDesc(),
      SongSortStrategy.lastPlayed =>
        isAsc ? filtered.sortByLastPlayed() : filtered.sortByLastPlayedDesc(),
      SongSortStrategy.fullPlays => filtered.sortByPlayCountDesc(),
      SongSortStrategy.dateAdded =>
        isAsc ? filtered.sortByDateAdded() : filtered.sortByDateAddedDesc(),
    };
  }

  void _sortSongsInMemory(List<Song> list) {
    if (!_usesLibrarySort) return;
    final lib = ref.read(libraryProvider);
    final isAsc = lib.isAscending;
    int cmpStr(String? a, String? b) =>
        (a ?? '').toLowerCase().compareTo((b ?? '').toLowerCase());
    int cmpInt(int a, int b) => a.compareTo(b);
    int cmpDate(DateTime? a, DateTime? b) {
      if (a == null && b == null) return 0;
      if (a == null) return -1;
      if (b == null) return 1;
      return a.compareTo(b);
    }

    list.sort((a, b) {
      if (lib.sortStrategy == SongSortStrategy.fullPlays) {
        final cmp = compareByFullPlays(a, b);
        return isAsc ? -cmp : cmp;
      }
      final raw = switch (lib.sortStrategy) {
        SongSortStrategy.title => cmpStr(a.title, b.title),
        SongSortStrategy.artist =>
          cmpStr(a.artist, b.artist) != 0
              ? cmpStr(a.artist, b.artist)
              : cmpStr(a.title, b.title),
        SongSortStrategy.album =>
          cmpStr(a.album, b.album) != 0
              ? cmpStr(a.album, b.album)
              : cmpInt(a.trackNumber ?? 0, b.trackNumber ?? 0),
        SongSortStrategy.duration => cmpInt(a.duration ?? 0, b.duration ?? 0),
        SongSortStrategy.year => cmpInt(a.year ?? 0, b.year ?? 0),
        SongSortStrategy.playCount => cmpInt(a.playCount, b.playCount),
        SongSortStrategy.lastPlayed => cmpDate(a.lastPlayed, b.lastPlayed),
        SongSortStrategy.dateAdded => a.dateAdded.compareTo(b.dateAdded),
        SongSortStrategy.fullPlays => 0,
      };
      return isAsc ? raw : -raw;
    });
  }

  /// Signed-in account favorites / history not already in the local list,
  /// shown after the local songs.
  Future<List<Song>> _onlineExtras() async {
    if (_source == SongSource.onDevice ||
        !ref.read(isOnlineConnectedProvider)) {
      return const [];
    }
    final online = switch (kind) {
      PagedQueryKind.favorites => await AccountDataSync.getAccountFavorites(),
      PagedQueryKind.history => await AccountDataSync.getAccountHistory(),
      PagedQueryKind.downloads => const <OnlineSong>[],
    };
    if (online.isEmpty) return const [];
    // Title and artist: a title alone merges different songs ("Intro").
    String key(String title, String? artist) =>
        '${title.toLowerCase()}|${(artist ?? '').toLowerCase()}';
    final local = _filterQuery();
    final titles = await local.titleProperty().findAll();
    final artists = await local.artistProperty().findAll();
    final seen = {
      for (var i = 0; i < titles.length; i++) key(titles[i], artists[i]),
    };
    final favorites = kind == PagedQueryKind.favorites;
    return [
      for (final (i, s) in online.indexed)
        if (seen.add(key(s.title, s.artist)))
          s.toSong()
            ..isFavorite = favorites
            // Playing one saves it with this date, so it must say where the
            // like sits, not "just now" (which jumped it to the top).
            ..dateAdded = favorites
                ? accountLikeDate(online.length - i)
                : DateTime.now(),
    ];
  }

  /// Favorites are one list, this phone's and the account's sorted together:
  /// a song keeps its row when playing it moves it into the library.
  Future<List<Song>> _mergedFavorites(List<Song> extra, {String? search}) async {
    final all = [
      ...await _filterQuery(search: search).findAll(),
      ...extra,
    ];
    _sortSongsInMemory(all);
    return all;
  }

  /// What was played together with [deviceId], as songs this phone can play:
  /// its own copy, the online song, or the other device's file while that
  /// is shared.
  Future<({List<Song> songs, int unplayable})> _deviceSongs(
    String deviceId,
  ) async {
    final tracks = ConnectRuntime.instance.history.songsOf(deviceId);
    if (tracks.isEmpty) return (songs: const <Song>[], unplayable: 0);
    final library = await ConnectLibraryIndex.of(
      await DbService.isar.songs.where().findAll(),
    );
    final linked = ConnectRuntime.instance.availableTargets.any(
      (t) => t.device.deviceId == deviceId && t.isConnected,
    );
    Song elsewhere(ConnectTrackDescriptor track) {
      final song = track.toPlaceholderSong();
      if (linked &&
          song.path.startsWith('connect-missing://') &&
          ConnectTrackDescriptor.lanUrls.containsKey(track.trackKey)) {
        song.path = '${ConnectTrackDescriptor.lanPathPrefix}${track.trackKey}';
      }
      return song;
    }

    final songs = [
      for (final track in tracks) library.find(track) ?? elsewhere(track),
    ];
    final playable = [
      for (final song in songs)
        if (!song.path.startsWith('connect-missing://')) song,
    ];
    return (songs: playable, unplayable: songs.length - playable.length);
  }

  void _onDeviceHistory() {
    final id = _deviceId;
    if (id == null || _disposed) return;
    // Unpaired: its chip is gone, so show this phone's history again.
    if (!ConnectRuntime.instance.availableTargets.any(
      (t) => t.device.deviceId == id,
    )) {
      _deviceId = null;
      _page = 0;
    }
    unawaited(refresh());
  }

  /// The current page (Favorites / History) or the first [limit] rows
  /// (downloads).
  Future<PagedSongs> _load({int limit = pageSize}) async {
    if (kind == PagedQueryKind.downloads) {
      _downloadDirs = (await DownloadFolders.all()).toList();
    }
    final deviceId = _deviceId;
    if (deviceId != null) {
      final (:songs, :unplayable) = await _deviceSongs(deviceId);
      _page = _page.clamp(0, math.max(0, (songs.length - 1) ~/ pageSize));
      return PagedSongs(
        items: songs.skip(_page * pageSize).take(pageSize).toList(),
        total: songs.length,
        totalMs: songs.fold(0, (sum, s) => sum + (s.duration ?? 0)),
        page: _page,
        source: _source,
        deviceId: deviceId,
        unplayable: unplayable,
      );
    }
    final localTotal = await _filterQuery().count();
    final extra = await _onlineExtras();
    if (extra.isNotEmpty) {
      _sortSongsInMemory(extra);
    }
    final total = localTotal + extra.length;
    final totalMs = [
      ...await _filterQuery().durationProperty().findAll(),
      for (final s in extra) s.duration,
    ].fold<int>(0, (sum, d) => sum + (d ?? 0));
    final needsFullSort =
        _usesLibrarySort &&
        ref.read(libraryProvider).sortStrategy == SongSortStrategy.fullPlays;
    if (!_paged) {
      final items = await _sortedQuery().limit(limit).findAll();
      if (needsFullSort) _sortSongsInMemory(items);
      return PagedSongs(
        items: items,
        total: total,
        totalMs: totalMs,
        source: _source,
      );
    }
    _page = _page.clamp(0, math.max(0, (total - 1) ~/ pageSize));
    final start = _page * pageSize;
    if (kind == PagedQueryKind.favorites && extra.isNotEmpty) {
      return PagedSongs(
        items: (await _mergedFavorites(
          extra,
        )).skip(start).take(pageSize).toList(),
        total: total,
        totalMs: totalMs,
        page: _page,
        source: _source,
      );
    }
    List<Song> local;
    if (needsFullSort) {
      final allLocal = await _sortedQuery().findAll();
      _sortSongsInMemory(allLocal);
      local = start < allLocal.length
          ? allLocal.skip(start).take(pageSize).toList()
          : <Song>[];
    } else {
      local = start < localTotal
          ? await _sortedQuery().offset(start).limit(pageSize).findAll()
          : <Song>[];
    }
    final items = [
      ...local,
      ...extra
          .skip(math.max(0, start - localTotal))
          .take(pageSize - local.length),
    ];
    return PagedSongs(
      items: items,
      total: total,
      totalMs: totalMs,
      page: _page,
      source: _source,
    );
  }

  @override
  Future<PagedSongs> build() async {
    // Riverpod 3 keeps this notifier across rebuilds but runs onDispose on
    // each one, so every build must undo it: a stale _disposed made refresh
    // (source chips, paging) a no-op and the DB watch stayed cancelled.
    _disposed = false;
    ref.onDispose(() {
      _disposed = true;
      _sub?.cancel();
      _debounce?.cancel();
      if (kind == PagedQueryKind.history) {
        ConnectRuntime.instance.history.removeListener(_onDeviceHistory);
      }
    });
    if (kind == PagedQueryKind.history) {
      ConnectRuntime.instance.history.addListener(_onDeviceHistory);
    }

    _sub = DbService.isar.songs.watchLazy().listen((_) {
      _debounce?.cancel();
      _debounce = Timer(const Duration(milliseconds: 500), () {
        if (!_disposed) {
          unawaited(refresh());
        }
      });
    });

    // Reload when the account connects / disconnects (cloud extras) or when
    // the song sort strategy / direction changes for Favorites / Downloads.
    ref.watch(isOnlineConnectedProvider);
    if (kind != PagedQueryKind.downloads) {
      ref.watch(accountDataRevisionProvider);
    }
    if (_usesLibrarySort) {
      ref.watch(libraryProvider.select((s) => (s.sortStrategy, s.isAscending)));
    }
    return _load();
  }

  Future<void> loadMore() async {
    final current = state.value;
    if (_paged ||
        current == null ||
        current.loadingMore ||
        current.items.length >= current.total) {
      return;
    }
    state = AsyncData(current.copyWith(loadingMore: true));
    try {
      final nextChunk = await _sortedQuery()
          .offset(current.items.length)
          .limit(pageSize)
          .findAll();
      final total = await _filterQuery().count();
      state = AsyncData(
        current.copyWith(
          items: [...current.items, ...nextChunk],
          total: total,
          loadingMore: false,
        ),
      );
    } catch (_) {
      state = AsyncData(current.copyWith(loadingMore: false));
    }
  }

  Future<void> refresh() async {
    final loaded = state.value?.items.length ?? pageSize;
    final page = _page, source = _source, device = _deviceId;
    final next = await _load(limit: math.max(pageSize, loaded));
    // A newer page / filter change already replaced this result.
    if (_disposed ||
        page != _page ||
        source != _source ||
        device != _deviceId) {
      return;
    }
    state = AsyncData(next);
  }

  Future<void> goToPage(int page) async {
    _page = page;
    await refresh();
  }

  Future<void> setSource(SongSource source) async {
    if (source == _source && _deviceId == null) return;
    _source = source;
    _deviceId = null;
    _page = 0;
    await refresh();
  }

  /// Shows what was played together with a paired device.
  Future<void> setDevice(String deviceId) async {
    if (deviceId == _deviceId) return;
    _deviceId = deviceId;
    _page = 0;
    await ConnectRuntime.instance.history.load();
    await refresh();
  }

  /// Every song of the current filter, for the play queue.
  Future<List<Song>> fetchAll({String? search}) async {
    final deviceId = _deviceId;
    // Search filters these itself, like the online extras.
    if (deviceId != null) return (await _deviceSongs(deviceId)).songs;
    if (kind == PagedQueryKind.favorites) {
      final extra = await _onlineExtras();
      if (extra.isNotEmpty) return _mergedFavorites(extra, search: search);
    }
    final local = await _sortedQuery(search: search).findAll();
    if (_usesLibrarySort &&
        ref.read(libraryProvider).sortStrategy == SongSortStrategy.fullPlays) {
      _sortSongsInMemory(local);
    }
    final extra = await _onlineExtras();
    if (extra.isNotEmpty) {
      _sortSongsInMemory(extra);
    }
    return [...local, ...extra];
  }
}

/// Backwards compatibility provider for [favorites].
final favoritesProvider = Provider.autoDispose<AsyncValue<List<Song>>>((ref) {
  return ref
      .watch(pagedSongsProvider(PagedQueryKind.favorites))
      .whenData((p) => p.items);
});

/// Backwards compatibility provider for [recentlyPlayedScreen].
final recentlyPlayedScreenProvider =
    Provider.autoDispose<AsyncValue<List<Song>>>((ref) {
      return ref
          .watch(pagedSongsProvider(PagedQueryKind.history))
          .whenData((p) => p.items);
    });
