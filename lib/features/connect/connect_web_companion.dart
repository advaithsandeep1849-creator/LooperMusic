import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:flutter/services.dart' show rootBundle;
import 'package:isar_community/isar.dart';
import 'package:looper_player/core/services/storage/db_service.dart';
import 'package:looper_player/features/playback/data/lyrics_service.dart';
import 'package:path/path.dart' as p;

import 'connect_media_share.dart';
import 'connect_pairing_service.dart';
import 'connect_runtime.dart';
import 'device_identity_service.dart';

/// Serves the self-contained Looper Web player (`assets/web/looper_web.html`)
/// and handles `/web-ws` + `/web-api/artwork` requests on the same HTTP server
/// already bound by [ConnectPairingService].
class ConnectWebCompanion {
  ConnectWebCompanion._();

  static final ConnectWebCompanion instance = ConnectWebCompanion._();

  static const String _assetPath = 'assets/web/looper_web.html';
  static const int _maxSessions = 24;

  final Random _random = Random.secure();
  final Map<String, DateTime> _sessions = {};
  final Set<WebSocket> _authenticatedSockets = {};
  String? _cachedHtml;

  bool isWebRoute(String path) =>
      path == '/' ||
      path == '/web' ||
      path == '/looper-web.html' ||
      path == '/download' ||
      path == '/web-ws' ||
      path == '/web-api/artwork';

  Future<void> handleHttpRequest(HttpRequest request) async {
    final path = request.uri.path;
    if (path == '/web-ws') {
      if (!WebSocketTransformer.isUpgradeRequest(request)) {
        request.response
          ..statusCode = HttpStatus.badRequest
          ..write('WebSocket upgrade required');
        await request.response.close();
        return;
      }
      final socket = await WebSocketTransformer.upgrade(request);
      unawaited(_handleWebSocket(socket));
      return;
    }

    if (path == '/web-api/artwork') {
      await _serveArtwork(request);
      return;
    }

    final html = await _loadHtml();
    request.response.statusCode = HttpStatus.ok;
    request.response.headers.contentType = ContentType.html;
    request.response.headers.set('Cache-Control', 'no-store');
    if (path == '/download') {
      request.response.headers.set(
        'Content-Disposition',
        'attachment; filename="looper-web.html"',
      );
    }
    request.response.write(html);
    await request.response.close();
  }

  Future<String> _loadHtml() async {
    return _cachedHtml ??= await rootBundle.loadString(_assetPath);
  }

  String _mintSessionToken() {
    final bytes = List<int>.generate(24, (_) => _random.nextInt(256));
    return base64UrlEncode(bytes).replaceAll('=', '');
  }

  bool _isValidToken(String? token) {
    if (token == null || token.isEmpty) return false;
    final exp = _sessions[token];
    if (exp == null) return false;
    if (DateTime.now().isAfter(exp)) {
      _sessions.remove(token);
      return false;
    }
    return true;
  }

  Future<void> _serveArtwork(HttpRequest request) async {
    final token = request.uri.queryParameters['token'];
    final songPath = request.uri.queryParameters['path'];
    if (!_isValidToken(token) || songPath == null || songPath.isEmpty) {
      request.response.statusCode = HttpStatus.forbidden;
      await request.response.close();
      return;
    }
    try {
      final song = await DbService.withRecovery(
        operation: 'web artwork lookup',
        action: (isar) =>
            isar.songs.filter().pathEqualTo(songPath).findFirst(),
      );
      final artPath = song?.artPath;
      if (artPath != null && artPath.isNotEmpty) {
        final file = File(artPath);
        if (await file.exists()) {
          final ext = p.extension(artPath).toLowerCase();
          request.response.statusCode = HttpStatus.ok;
          request.response.headers.contentType = ContentType(
            'image',
            ext == '.png' ? 'png' : 'jpeg',
          );
          await request.response.addStream(file.openRead());
          await request.response.close();
          return;
        }
      }
    } catch (_) {}
    request.response.statusCode = HttpStatus.notFound;
    await request.response.close();
  }

  Future<void> _handleWebSocket(WebSocket socket) async {
    var authed = false;
    try {
      await for (final raw in socket) {
        if (raw is! String) continue;
        final dynamic decoded;
        try {
          decoded = jsonDecode(raw);
        } catch (_) {
          continue;
        }
        if (decoded is! Map<String, dynamic>) continue;
        final type = decoded['type'];

        if (!authed) {
          if (type != 'auth') {
            _send(socket, {'type': 'auth_error', 'error': 'Authenticate first'});
            continue;
          }
          final token = decoded['sessionToken']?.toString();
          final pin = decoded['pin']?.toString().trim() ?? '';
          final pairing = ConnectPairingService.instance;
          final pinValid =
              pin.isNotEmpty &&
              pairing.pin != null &&
              pin == pairing.pin &&
              (pairing.pinExpiresAt == null ||
                  DateTime.now().isBefore(pairing.pinExpiresAt!));

          if (_isValidToken(token) || pinValid) {
            final issued = _isValidToken(token) ? token! : _mintSessionToken();
            _sessions[issued] = DateTime.now().add(const Duration(hours: 12));
            while (_sessions.length > _maxSessions) {
              _sessions.remove(_sessions.keys.first);
            }
            authed = true;
            _authenticatedSockets.add(socket);
            final identity = await DeviceIdentityService.instance.load();
            _send(socket, {
              'type': 'auth_ok',
              'sessionToken': issued,
              'deviceName': identity.name,
            });
          } else {
            _send(socket, {
              'type': 'auth_error',
              'error': 'Invalid or expired Connect PIN',
            });
          }
          continue;
        }

        await _handleAuthedMessage(socket, type, decoded);
      }
    } catch (_) {
    } finally {
      _authenticatedSockets.remove(socket);
      try {
        await socket.close();
      } catch (_) {}
    }
  }

  Future<void> _handleAuthedMessage(
    WebSocket socket,
    dynamic type,
    Map<String, dynamic> msg,
  ) async {
    switch (type) {
      case 'get_library':
        final songs = await DbService.withRecovery(
          operation: 'web library songs',
          action: (isar) => isar.songs.where().findAll(),
        );
        final playlists = await DbService.withRecovery(
          operation: 'web library playlists',
          action: (isar) => isar.playlists.where().findAll(),
        );
        final runtime = ConnectRuntime.instance;
        final chat = runtime.room.messages
            .map((m) => m.toJson())
            .toList(growable: false);
        _send(socket, {
          'type': 'library',
          'songs': [
            for (final s in songs)
              {
                'id': s.id,
                'title': s.title,
                'artist': s.artist ?? 'Unknown Artist',
                'album': s.album ?? '',
                'durationMs': s.duration,
                'path': s.path,
                'isRemote': s.isRemote,
                'hasArt': s.artPath != null && s.artPath!.isNotEmpty,
              },
          ],
          'playlists': [
            for (final pl in playlists)
              {
                'id': pl.id,
                'name': pl.name,
                'songPaths': pl.songPaths,
              },
          ],
          'snapshot': runtime.localSnapshotBuilder?.call(),
          'chat': chat,
        });
        break;

      case 'request_stream':
        final songPath = msg['path']?.toString();
        if (songPath == null || songPath.isEmpty) return;
        final fullUrl =
            ConnectMediaShare.instance.urlForSongPath(songPath) ??
            ConnectMediaShare.instance.urlFor(songPath);
        if (fullUrl != null) {
          final uri = Uri.tryParse(fullUrl);
          _send(socket, {
            'type': 'stream_url',
            'path': songPath,
            'url': uri != null ? uri.path : fullUrl,
          });
        }
        break;

      case 'get_lyrics':
        final songPath = msg['path']?.toString();
        if (songPath == null || songPath.isEmpty) return;
        String rawLrc = '';
        String plain = '';
        final lrcFile = File(p.setExtension(songPath, '.lrc'));
        if (await lrcFile.exists()) {
          rawLrc = await lrcFile.readAsString();
        } else {
          final song = await DbService.withRecovery(
            operation: 'web lyrics lookup',
            action: (isar) =>
                isar.songs.filter().pathEqualTo(songPath).findFirst(),
          );
          if (song != null) {
            final res = await LyricsService().getLyrics(
              trackName: song.title,
              artistName: song.artist ?? '',
              albumName: song.album ?? '',
              durationSeconds: ((song.duration ?? 0) / 1000).round(),
            );
            rawLrc = res?.syncedLyrics ?? '';
            plain = res?.plainLyrics ?? '';
          }
        }
        _send(socket, {
          'type': 'lyrics',
          'path': songPath,
          'rawLrc': rawLrc,
          'plainLyrics': plain,
        });
        break;

      case 'control':
        final cmd = msg['command'];
        if (cmd is Map<String, dynamic>) {
          await ConnectRuntime.instance.onRemoteCommand?.call(
            'web-browser',
            cmd,
          );
          final snap = ConnectRuntime.instance.localSnapshotBuilder?.call();
          _broadcast({'type': 'snapshot', 'snapshot': snap});
        }
        break;

      case 'send_chat':
        final text = msg['text']?.toString().trim() ?? '';
        if (text.isEmpty) return;
        final sent = await ConnectRuntime.instance.room.sendMessage(text);
        if (sent != null) {
          _broadcast({'type': 'chat_message', 'message': sent.toJson()});
        }
        break;
    }
  }

  void _send(WebSocket socket, Map<String, Object?> payload) {
    if (socket.readyState == WebSocket.open) {
      socket.add(jsonEncode(payload));
    }
  }

  void _broadcast(Map<String, Object?> payload) {
    final encoded = jsonEncode(payload);
    for (final s in _authenticatedSockets.toList()) {
      if (s.readyState == WebSocket.open) {
        s.add(encoded);
      }
    }
  }
}
