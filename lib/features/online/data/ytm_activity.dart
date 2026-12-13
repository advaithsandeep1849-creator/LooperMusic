import 'dart:async';
import 'dart:math';

import 'package:looper_player/core/utils/logger_helper.dart';
import 'package:looper_player/features/microg/data/account_auth.dart';
import 'package:looper_player/features/online/data/account_data_sync.dart';
import 'package:looper_player/features/online/data/innertube.dart';
import 'package:looper_player/features/online/data/online_api.dart';
import 'package:looper_player/features/online/data/online_settings.dart';
import 'package:looper_player/features/online/data/parsers.dart';
import 'package:looper_player/features/online/data/sync_queue.dart';

/// Mirrors user activity and library edits to the signed-in YouTube Music
/// account via [SyncQueue] (offline-safe) or direct InnerTube calls.
/// Nothing is sent when signed out or when "Use my account" is off.
abstract final class YtmActivity {
  static const _tag = 'YtmActivity';
  static final _random = Random();
  static bool _wired = false;

  static void ensureInitialized() {
    if (_wired) return;
    _wired = true;
    SyncQueue.instance.executor ??= _executeQueued;
  }

  static String rawPlaylistId(String id) =>
      id.startsWith('VL') ? id.substring(2) : id;

  static String _accountKey() {
    final s = AccountAuth.instance.state.value.session;
    return s?.microgAccount ?? s?.displayName ?? 'default';
  }

  static Future<bool> _hasAuth() async =>
      (await AccountAuth.instance.headers()).isNotEmpty;

  /// Heart on/off -> the song's Like on YouTube Music.
  static Future<void> like(
    String videoId,
    bool liked, {
    OnlineSong? song,
  }) async {
    ensureInitialized();
    if (!await _hasAuth()) return;
    unawaited(AccountDataSync.noteFavorite(videoId, liked, song: song));
    await SyncQueue.instance.enqueue(
      liked ? SyncWriteKind.like : SyncWriteKind.removelike,
      {'videoId': videoId},
      accountKey: _accountKey(),
    );
  }

  /// "Not interested" / thumbs down -> YouTube Music Dislike (or remove).
  static Future<void> dislike(String videoId, bool disliked) async {
    ensureInitialized();
    if (!OnlineSettingsNotifier.current.sendDislikesToYouTube) return;
    if (!await _hasAuth()) return;
    if (disliked) {
      unawaited(AccountDataSync.noteFavorite(videoId, false));
    }
    await SyncQueue.instance.enqueue(
      disliked ? SyncWriteKind.dislike : SyncWriteKind.removelike,
      {'videoId': videoId},
      accountKey: _accountKey(),
    );
  }

  /// A play -> the account's history (skipped during Private Session or when
  /// "Send plays to YouTube history" is off).
  static Future<void> report(String videoId) async {
    ensureInitialized();
    final settings = OnlineSettingsNotifier.current;
    if (!settings.sendHistoryToYouTube || settings.isPrivateSession) return;
    if (!await _hasAuth()) return;
    await SyncQueue.instance.enqueue(SyncWriteKind.history, {
      'videoId': videoId,
    }, accountKey: _accountKey());
  }

  /// Follow / unfollow an artist channel (`UC...`).
  static Future<void> subscribe(
    String channelId,
    bool subscribed, {
    OnlineCollection? artist,
  }) async {
    ensureInitialized();
    if (channelId.isEmpty || !await _hasAuth()) return;
    if (artist != null) {
      unawaited(AccountDataSync.noteArtistSubscription(artist, subscribed));
    }
    await SyncQueue.instance.enqueue(
      subscribed ? SyncWriteKind.subscribe : SyncWriteKind.unsubscribe,
      {'channelId': channelId},
      accountKey: _accountKey(),
    );
  }

  /// Save / remove a public playlist or album (`OLAK5uy_...` / `PL...`).
  static Future<void> savePlaylistOrAlbum(
    String playlistId,
    bool saved, {
    OnlineCollection? collection,
  }) async {
    ensureInitialized();
    final raw = rawPlaylistId(playlistId);
    if (raw.isEmpty || !await _hasAuth()) return;
    if (collection != null) {
      if (collection.kind == CollectionKind.album) {
        unawaited(AccountDataSync.noteAlbumSaved(collection, saved));
      } else {
        unawaited(AccountDataSync.notePlaylistSaved(collection, saved));
      }
    }
    await SyncQueue.instance.enqueue(
      saved ? SyncWriteKind.savePlaylist : SyncWriteKind.unsavePlaylist,
      {'playlistId': raw},
      accountKey: _accountKey(),
    );
  }

  /// Creates a new YouTube Music playlist; returns its browse id (`VL...`)
  /// on success, or null if signed out / failed.
  static Future<String?> createPlaylist(
    String title, {
    String privacyStatus = 'PRIVATE',
    List<String> videoIds = const [],
  }) async {
    ensureInitialized();
    if (!await _hasAuth()) return null;
    final cleanIds = [
      for (final id in videoIds)
        if (id.isNotEmpty) id,
    ];
    try {
      final res = await InnerTube.instance.music('playlist/create', {
        'title': title.trim(),
        'privacyStatus': privacyStatus,
        if (cleanIds.isNotEmpty) 'videoIds': cleanIds,
      });
      final createdId =
          res['playlistId'] as String? ??
          findAll(res, 'browseEndpoint').firstOrNull?['browseId'] as String?;
      if (createdId == null || createdId.isEmpty) return null;
      final raw = rawPlaylistId(createdId);
      final browseId = 'VL$raw';
      await AccountDataSync.notePlaylistCreated(
        OnlineCollection(
          browseId: browseId,
          title: title.trim(),
          kind: CollectionKind.playlist,
          subtitle: '${cleanIds.length} songs',
          isOwned: true,
          playlistId: raw,
        ),
      );
      return browseId;
    } catch (e) {
      LoggerHelper.write('$_tag: createPlaylist failed', e);
      return null;
    }
  }

  /// Adds [videoIds] directly to a YouTube playlist. Tries immediately when
  /// online and falls back to [SyncQueue] on transient network failures.
  /// Returns true if applied or queued, false if rejected (e.g. not owned).
  static Future<bool> addToPlaylist(
    String playlistId,
    List<String> videoIds,
  ) async {
    ensureInitialized();
    final raw = rawPlaylistId(playlistId);
    final ids = {
      for (final id in videoIds)
        if (id.isNotEmpty) id,
    }.toList();
    if (raw.isEmpty || ids.isEmpty || !await _hasAuth()) return false;
    try {
      await InnerTube.instance.music('browse/edit_playlist', {
        'playlistId': raw,
        'actions': [
          for (final id in ids)
            {'action': 'ACTION_ADD_VIDEO', 'addedVideoId': id},
        ],
      });
      return true;
    } on InnerTubeException catch (e) {
      LoggerHelper.write('$_tag: addToPlaylist failed (${e.status})', e);
      if (e.status == 400 || e.status == 403 || e.status == 404) return false;
      await SyncQueue.instance.enqueue(SyncWriteKind.playlistAdd, {
        'playlistId': raw,
        'videoIds': ids,
      }, accountKey: _accountKey());
      return true;
    } catch (e) {
      LoggerHelper.write('$_tag: addToPlaylist queued offline', e);
      await SyncQueue.instance.enqueue(SyncWriteKind.playlistAdd, {
        'playlistId': raw,
        'videoIds': ids,
      }, accountKey: _accountKey());
      return true;
    }
  }

  /// Removes [videoId] from an owned YouTube playlist. If [setVideoId] is
  /// missing, re-fetches the playlist page to resolve it before removing.
  static Future<bool> removeFromPlaylist(
    String playlistId,
    String videoId, {
    String? setVideoId,
  }) async {
    ensureInitialized();
    final raw = rawPlaylistId(playlistId);
    if (raw.isEmpty || videoId.isEmpty || !await _hasAuth()) return false;

    var resolvedSetId = setVideoId;
    if (resolvedSetId == null || resolvedSetId.isEmpty) {
      try {
        final page = await OnlineApi.page('VL$raw');
        resolvedSetId = page.songs
            .where((s) => s.videoId == videoId && s.setVideoId != null)
            .firstOrNull
            ?.setVideoId;
      } catch (_) {}
    }
    if (resolvedSetId == null || resolvedSetId.isEmpty) return false;

    try {
      await InnerTube.instance.music('browse/edit_playlist', {
        'playlistId': raw,
        'actions': [
          {
            'action': 'ACTION_REMOVE_VIDEO',
            'removedVideoId': videoId,
            'setVideoId': resolvedSetId,
          },
        ],
      });
      return true;
    } on InnerTubeException catch (e) {
      LoggerHelper.write('$_tag: removeFromPlaylist failed (${e.status})', e);
      if (e.status == 400 || e.status == 403 || e.status == 404) return false;
      await SyncQueue.instance.enqueue(SyncWriteKind.playlistRemove, {
        'playlistId': raw,
        'videoId': videoId,
        'setVideoId': resolvedSetId,
      }, accountKey: _accountKey());
      return true;
    } catch (e) {
      LoggerHelper.write('$_tag: removeFromPlaylist queued offline', e);
      await SyncQueue.instance.enqueue(SyncWriteKind.playlistRemove, {
        'playlistId': raw,
        'videoId': videoId,
        'setVideoId': resolvedSetId,
      }, accountKey: _accountKey());
      return true;
    }
  }

  static Future<bool> renamePlaylist(String playlistId, String newTitle) async {
    ensureInitialized();
    final raw = rawPlaylistId(playlistId);
    final title = newTitle.trim();
    if (raw.isEmpty || title.isEmpty || !await _hasAuth()) return false;
    try {
      await InnerTube.instance.music('browse/edit_playlist', {
        'playlistId': raw,
        'actions': [
          {'action': 'ACTION_SET_PLAYLIST_NAME', 'playlistName': title},
        ],
      });
      await AccountDataSync.notePlaylistRenamed(raw, title);
      return true;
    } catch (e) {
      LoggerHelper.write('$_tag: renamePlaylist failed', e);
      return false;
    }
  }

  static Future<bool> deletePlaylist(String playlistId) async {
    ensureInitialized();
    final raw = rawPlaylistId(playlistId);
    if (raw.isEmpty || !await _hasAuth()) return false;
    try {
      await InnerTube.instance.music('playlist/delete', {'playlistId': raw});
      await AccountDataSync.notePlaylistRemoved(raw);
      return true;
    } catch (e) {
      LoggerHelper.write('$_tag: deletePlaylist failed', e);
      return false;
    }
  }

  /// Sends a YouTube Music `feedback` token (e.g. remove from watch/search
  /// history or dismiss recommendation).
  static Future<void> sendFeedback(
    String feedbackToken, {
    String? removedHistoryVideoId,
  }) async {
    ensureInitialized();
    if (feedbackToken.isEmpty || !await _hasAuth()) return;
    if (removedHistoryVideoId != null) {
      unawaited(AccountDataSync.removeHistoryItem(removedHistoryVideoId));
    }
    await SyncQueue.instance.enqueue(SyncWriteKind.feedback, {
      'feedbackToken': feedbackToken,
    }, accountKey: _accountKey());
  }

  static Future<void> _executeQueued(PendingWrite w) async {
    final auth = await AccountAuth.instance.headers();
    if (auth.isEmpty) {
      throw InnerTubeException('Not signed in', status: 401);
    }
    switch (w.kind) {
      case SyncWriteKind.like:
        await InnerTube.instance.music('like/like', {
          'target': {'videoId': w.args['videoId']},
        });
      case SyncWriteKind.dislike:
        await InnerTube.instance.music('like/dislike', {
          'target': {'videoId': w.args['videoId']},
        });
      case SyncWriteKind.removelike:
        await InnerTube.instance.music('like/removelike', {
          'target': {'videoId': w.args['videoId']},
        });
      case SyncWriteKind.subscribe:
        await InnerTube.instance.music('subscription/subscribe', {
          'channelIds': [w.args['channelId']],
        });
      case SyncWriteKind.unsubscribe:
        await InnerTube.instance.music('subscription/unsubscribe', {
          'channelIds': [w.args['channelId']],
        });
      case SyncWriteKind.savePlaylist:
        await InnerTube.instance.music('like/like', {
          'target': {'playlistId': w.args['playlistId']},
        });
      case SyncWriteKind.unsavePlaylist:
        await InnerTube.instance.music('like/removelike', {
          'target': {'playlistId': w.args['playlistId']},
        });
      case SyncWriteKind.playlistAdd:
        final ids = (w.args['videoIds'] as List? ?? const []).cast<String>();
        await InnerTube.instance.music('browse/edit_playlist', {
          'playlistId': w.args['playlistId'],
          'actions': [
            for (final id in ids)
              {'action': 'ACTION_ADD_VIDEO', 'addedVideoId': id},
          ],
        });
      case SyncWriteKind.playlistRemove:
        await InnerTube.instance.music('browse/edit_playlist', {
          'playlistId': w.args['playlistId'],
          'actions': [
            {
              'action': 'ACTION_REMOVE_VIDEO',
              'removedVideoId': w.args['videoId'],
              'setVideoId': w.args['setVideoId'],
            },
          ],
        });
      case SyncWriteKind.feedback:
        await InnerTube.instance.music('feedback', {
          'feedbackTokens': [w.args['feedbackToken']],
        });
      case SyncWriteKind.history:
        await _sendHistoryPing(w.args['videoId'] as String, auth);
    }
  }

  static Future<void> _sendHistoryPing(
    String videoId,
    Map<String, String> auth,
  ) async {
    final body = await InnerTube.instance.music('player', {
      'videoId': videoId,
    }, automatic: true);
    final tracking = body['playbackTracking'] as Map?;
    final base =
        (tracking?['videostatsPlaybackUrl'] as Map?)?['baseUrl'] as String?;
    if (base == null) {
      final status = (body['playabilityStatus'] as Map?)?['status'];
      LoggerHelper.write('$_tag: no playbackTracking for $videoId ($status)');
      return;
    }
    final uri = Uri.parse(base);
    final url = uri.replace(
      queryParameters: {
        ...uri.queryParameters,
        'ver': '2',
        'c': 'WEB_REMIX',
        'cpn': _cpn(),
      },
    );
    final res = await InnerTube.instance.client
        .get(url, headers: {'User-Agent': InnerTubeClients.browserUa, ...auth})
        .timeout(const Duration(seconds: 10));
    LoggerHelper.write('$_tag: $videoId -> HTTP ${res.statusCode}');
  }

  // Client playback nonce: 16 chars from the URL-safe base64 alphabet.
  static String _cpn() {
    const abc =
        'ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-_';
    return String.fromCharCodes(
      List.generate(16, (_) => abc.codeUnitAt(_random.nextInt(abc.length))),
    );
  }
}
