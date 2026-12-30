import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:looper_player/core/utils/logger_helper.dart';

import 'connect_direct_codes.dart';
import 'connect_media_share.dart';

/// The "phone as server" half of an internet link: a listener on the inviting
/// phone, open only while an invite is waiting or a tunnel is in use.
///
/// It is separate from the Wi-Fi server on purpose: PIN pairing, control
/// sockets and shared files are never reachable from the internet. It offers
/// three things only: handing out an invite to whoever has its short link,
/// taking a joining phone's reply, and (for hosts reachable
/// just through one forwarded TCP port) a tunnel for the encrypted WebRTC
/// packets.
class ConnectDirectHost {
  static const preferredPort = connectDirectPort;
  static const _maxReply = 16 * 1024;

  /// Checks and accepts a reply. Returns the sid to tunnel for, or null.
  Future<String?> Function(String replyLink)? onReply;

  /// The invite a short link stands for ([ConnectShortInvite.seal]), or null.
  String? Function(String id)? onFetchInvite;

  /// Checks a saved phone's request to link again. Returns the reply code and
  /// its sid, or null.
  Future<({String sid, String reply})?> Function(String request)? onRelink;

  /// This phone's own WebRTC UDP address for [sid].
  ({InternetAddress address, int port})? Function(String sid)? localCandidate;

  final Random _random = Random.secure();
  final Map<String, String> _sidByTunnelKey = {};
  final Set<ConnectUdpTunnel> _tunnels = {};
  final List<DateTime> _recentReplies = [];
  HttpServer? _server;

  int get port => _server?.port ?? 0;
  bool get hasTunnels => _tunnels.isNotEmpty;

  Future<void> start() async {
    if (_server != null) return;
    HttpServer? server;
    for (final (address, port) in [
      (InternetAddress.anyIPv6, preferredPort),
      (InternetAddress.anyIPv4, preferredPort),
      (InternetAddress.anyIPv6, 0),
      (InternetAddress.anyIPv4, 0),
    ]) {
      try {
        // anyIPv6 without v6Only also accepts IPv4.
        server = await HttpServer.bind(address, port);
        break;
      } on SocketException {
        continue;
      }
    }
    if (server == null) throw StateError('Could not open a port to listen on.');
    server.idleTimeout = const Duration(seconds: 15);
    _server = server;
    server.listen(
      (request) => unawaited(_handle(request).catchError((Object _) {})),
      onError: (_) {},
    );
  }

  Future<void> stop() async {
    final server = _server;
    _server = null;
    _sidByTunnelKey.clear();
    for (final tunnel in _tunnels.toList()) {
      await tunnel.close();
    }
    _tunnels.clear();
    await server?.close(force: true);
  }

  /// Addresses to put in an invite: [publicAddress] (set by the user for a
  /// forwarded port), public IPs of this phone, then its Wi-Fi address.
  Future<List<String>> endpoints({String publicAddress = ''}) async {
    final out = <String>[];
    final manual = publicAddress.trim();
    if (manual.isNotEmpty) {
      final parsed =
          parseEndpoint(manual) ?? parseEndpoint(formatEndpoint(manual, port));
      if (parsed != null) out.add(formatEndpoint(parsed.host, parsed.port));
    }
    try {
      for (final interface in await NetworkInterface.list()) {
        for (final address in interface.addresses) {
          if (isGlobalIPv6(address)) {
            out.add(formatEndpoint(address.address, port));
          }
        }
      }
    } catch (error) {
      LoggerHelper.write('Connect: could not list addresses', error);
    }
    final lan = await ConnectMediaShare.lanAddress();
    // Keep a slot for it: it links same-Wi-Fi phones without a reply code.
    final trimmed = out.take(lan == null ? 6 : 5).toList();
    if (lan != null) trimmed.add(formatEndpoint(lan, port));
    return trimmed;
  }

  bool _allowReply() {
    final now = DateTime.now();
    _recentReplies.removeWhere(
      (t) => now.difference(t) > const Duration(minutes: 1),
    );
    if (_recentReplies.length >= 20) return false;
    _recentReplies.add(now);
    return true;
  }

  Future<void> _handle(HttpRequest request) async {
    final response = request.response;
    Future<void> fail(int status) async {
      response.statusCode = status;
      await response.close();
    }

    final path = request.uri.path;
    if (request.method == 'POST' && (path == '/reply' || path == '/relink')) {
      if (!_allowReply()) return fail(HttpStatus.tooManyRequests);
      final bytes = <int>[];
      await for (final chunk in request.timeout(const Duration(seconds: 10))) {
        bytes.addAll(chunk);
        if (bytes.length > _maxReply) {
          return fail(HttpStatus.requestEntityTooLarge);
        }
      }
      final text = utf8.decode(bytes, allowMalformed: true);
      final relink = path == '/relink' ? await onRelink?.call(text) : null;
      final sid = path == '/relink' ? relink?.sid : await onReply?.call(text);
      if (sid == null) return fail(HttpStatus.forbidden);
      final key = List.generate(
        16,
        (_) => _random.nextInt(256).toRadixString(16).padLeft(2, '0'),
      ).join();
      _sidByTunnelKey[key] = sid;
      response.headers.contentType = ContentType.json;
      response.write(jsonEncode({'tunnel': key, 'reply': ?relink?.reply}));
      await response.close();
      return;
    }
    if (request.method == 'GET' && path == '/invite') {
      if (!_allowReply()) return fail(HttpStatus.tooManyRequests);
      final body = onFetchInvite?.call(request.uri.queryParameters['id'] ?? '');
      if (body == null) return fail(HttpStatus.notFound);
      response.headers.contentType = ContentType.json;
      response.write(body);
      await response.close();
      return;
    }
    if (request.uri.path == '/tunnel' &&
        WebSocketTransformer.isUpgradeRequest(request)) {
      // One use per reply.
      final sid = _sidByTunnelKey.remove(request.uri.queryParameters['key']);
      final target = sid == null ? null : localCandidate?.call(sid);
      if (target == null) return fail(HttpStatus.forbidden);
      final socket = await WebSocketTransformer.upgrade(request);
      final tunnel = await ConnectUdpTunnel.open(
        socket,
        target.address,
        sendTo: target.port,
      );
      _tunnels.add(tunnel);
      unawaited(tunnel.done.whenComplete(() => _tunnels.remove(tunnel)));
      return;
    }
    return fail(HttpStatus.notFound);
  }
}

/// Carries UDP packets of one WebRTC link through a WebSocket. Each end binds
/// a UDP socket on its own address next to the WebRTC one, so WebRTC sees the
/// other phone as if it were a local address. The packets are already
/// encrypted (DTLS) between the two phones.
class ConnectUdpTunnel {
  ConnectUdpTunnel._(this._socket, this._udp, this._peerPort) {
    _socket.pingInterval = const Duration(seconds: 20);
    _udp.listen((event) {
      if (event != RawSocketEvent.read) return;
      for (var d = _udp.receive(); d != null; d = _udp.receive()) {
        // Only this device's own WebRTC socket may use the tunnel.
        if (d.address != _udp.address) continue;
        _peerPort ??= d.port;
        if (d.port != _peerPort) continue;
        if (_socket.readyState == WebSocket.open) _socket.add(d.data);
      }
    }, onError: (_) => unawaited(close()));
    _socket.listen(
      (message) {
        final port = _peerPort;
        if (message is! List<int> || message.length > 2048 || port == null) {
          return;
        }
        try {
          _udp.send(message, _udp.address, port);
        } catch (_) {}
      },
      onDone: () => unawaited(close()),
      onError: (_) => unawaited(close()),
    );
  }

  final WebSocket _socket;
  final RawDatagramSocket _udp;
  final Completer<void> _done = Completer<void>();
  int? _peerPort;

  /// UDP port WebRTC should send to.
  int get port => _udp.port;
  Future<void> get done => _done.future;

  /// [sendTo] is the local WebRTC port; when null it's learned from the first
  /// packet.
  static Future<ConnectUdpTunnel> open(
    WebSocket socket,
    InternetAddress address, {
    int? sendTo,
  }) async {
    try {
      final udp = await RawDatagramSocket.bind(address, 0);
      return ConnectUdpTunnel._(socket, udp, sendTo);
    } catch (_) {
      await socket.close();
      rethrow;
    }
  }

  Future<void> close() async {
    if (_done.isCompleted) return;
    _done.complete();
    _udp.close();
    try {
      await _socket.close();
    } catch (_) {}
  }
}

/// The first of [endpoints] that accepts a connection, or null.
Future<String?> firstReachableEndpoint(List<String> endpoints) async {
  if (endpoints.isEmpty) return null;
  final result = Completer<String?>();
  var left = endpoints.length;
  for (final endpoint in endpoints) {
    final target = parseEndpoint(endpoint)!;
    unawaited(() async {
      try {
        final socket = await Socket.connect(
          target.host,
          target.port,
          timeout: const Duration(seconds: 5),
        );
        socket.destroy();
        if (!result.isCompleted) result.complete(endpoint);
      } catch (_) {
        // Not reachable this way.
      } finally {
        if (--left == 0 && !result.isCompleted) result.complete(null);
      }
    }());
  }
  return result.future;
}

/// Asks a saved phone at [endpoint] to link again. Null when it refuses.
Future<({String host, int port, String tunnelKey, String reply})?>
sendRelinkRequest(String endpoint, String body) async {
  final target = parseEndpoint(endpoint)!;
  final client = HttpClient()..connectionTimeout = const Duration(seconds: 6);
  try {
    final request = await client.postUrl(
      Uri(
        scheme: 'http',
        host: target.host,
        port: target.port,
        path: '/relink',
      ),
    );
    request.followRedirects = false;
    request.write(body);
    // The other phone gathers its addresses first, up to 5 seconds.
    final response = await request.close().timeout(const Duration(seconds: 20));
    if (response.statusCode != HttpStatus.ok) return null;
    final text = await utf8.decoder
        .bind(response)
        .join()
        .timeout(const Duration(seconds: 5));
    final json = jsonDecode(text) as Map;
    final (key, reply) = (json['tunnel'], json['reply']);
    if (key is! String || reply is! String) return null;
    return (host: target.host, port: target.port, tunnelKey: key, reply: reply);
  } finally {
    client.close(force: true);
  }
}

const _invitePageHost = 'looper-player.web.app';

/// Checks outgoing IPv6 to the invite page without sending the invite.
Future<bool> canReachInvitePageOverIPv6() async {
  try {
    final addresses = await InternetAddress.lookup(
      _invitePageHost,
      type: InternetAddressType.IPv6,
    ).timeout(const Duration(seconds: 2));
    final results = await Future.wait(
      addresses.map((address) async {
        try {
          final socket = await Socket.connect(
            address,
            443,
            timeout: const Duration(seconds: 2),
          );
          socket.destroy();
          return true;
        } on IOException {
          return false;
        }
      }),
    );
    return results.contains(true);
  } on IOException {
    return false;
  } on TimeoutException {
    return false;
  }
}

/// [link] as a web link when the page behind it answers, else as it is: with
/// the site down a tap would only show an error, and the `looper://` form
/// needs no site. The request says nothing about the invite.
Future<String> shareableLink(String link, {Uri? page}) async {
  final client = HttpClient()..connectionTimeout = const Duration(seconds: 3);
  try {
    final request = await client.headUrl(
      page ?? Uri.https(_invitePageHost, '/j'),
    );
    final response = await request.close().timeout(const Duration(seconds: 3));
    if (response.statusCode == HttpStatus.ok) return webLink(link);
    LoggerHelper.record('Connect link page: status ${response.statusCode}');
  } catch (error) {
    LoggerHelper.write('Connect link page cannot be reached', error);
  } finally {
    client.close(force: true);
  }
  return link;
}

/// Joining side: fetches the invite behind a short link. No invite and
/// `answered` means the phone was reached, but the invite is used or expired.
Future<({ConnectDirectInvite? invite, bool answered})> fetchShortInvite(
  ConnectShortInvite short,
) async {
  final client = HttpClient()..connectionTimeout = const Duration(seconds: 6);
  final found = Completer<ConnectDirectInvite?>();
  var answered = false;
  Future<void> attempt(String endpoint) async {
    try {
      final target = parseEndpoint(endpoint)!;
      final request = await client.getUrl(
        Uri(
          scheme: 'http',
          host: target.host,
          port: target.port,
          path: '/invite',
          queryParameters: {'id': ConnectShortInvite.idOf(short.token)},
        ),
      );
      request.followRedirects = false;
      final response = await request.close();
      if (response.statusCode == HttpStatus.notFound) answered = true;
      if (response.statusCode != HttpStatus.ok) return;
      final bytes = <int>[];
      await for (final chunk in response) {
        bytes.addAll(chunk);
        if (bytes.length > ConnectDirectHost._maxReply) return;
      }
      final invite = short.open(utf8.decode(bytes));
      if (invite != null && !found.isCompleted) found.complete(invite);
    } catch (_) {
      // Not reachable this way.
    }
  }

  unawaited(
    Future.wait([
      for (final endpoint in short.endpoints)
        attempt(
          endpoint,
        ).timeout(const Duration(seconds: 10), onTimeout: () {}),
    ]).then((_) {
      if (!found.isCompleted) found.complete(null);
    }),
  );
  try {
    return (invite: await found.future, answered: answered);
  } finally {
    client.close(force: true);
  }
}

/// Joining side: hands [replyLink] straight to the inviting phone at the first
/// of [endpoints] that answers. Null when none is reachable, which is normal
/// when that phone is on mobile data.
Future<({String host, int port, String tunnelKey})?> deliverDirectReply(
  List<String> endpoints,
  String replyLink,
) async {
  if (endpoints.isEmpty) return null;
  final result = Completer<({String host, int port, String tunnelKey})?>();
  final client = HttpClient()..connectionTimeout = const Duration(seconds: 6);
  var left = endpoints.length;
  Future<void> attempt(String endpoint) async {
    try {
      final target = parseEndpoint(endpoint)!;
      final request = await client.postUrl(
        Uri(
          scheme: 'http',
          host: target.host,
          port: target.port,
          path: '/reply',
        ),
      );
      request.followRedirects = false;
      request.write(replyLink);
      final response = await request.close().timeout(
        const Duration(seconds: 10),
      );
      final body = await utf8.decoder
          .bind(response)
          .join()
          .timeout(const Duration(seconds: 5));
      if (response.statusCode != HttpStatus.ok) return;
      final key = (jsonDecode(body) as Map)['tunnel'];
      if (key is String && !result.isCompleted) {
        result.complete((host: target.host, port: target.port, tunnelKey: key));
      }
    } catch (_) {
      // Not reachable this way.
    } finally {
      if (--left == 0 && !result.isCompleted) result.complete(null);
    }
  }

  for (final endpoint in endpoints) {
    unawaited(attempt(endpoint));
  }
  try {
    return await result.future;
  } finally {
    client.close(force: true);
  }
}
