import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:flutter_webrtc/flutter_webrtc.dart';
import 'package:looper_player/core/utils/logger_helper.dart';

import 'connect_direct_codes.dart';
import 'connect_media_share.dart';
import 'connect_pairing_service.dart';
import 'connect_roaming.dart';
import 'connect_routes.dart';

/// The other phone of an internet link.
class ConnectRtcPeer {
  const ConnectRtcPeer({required this.deviceId, required this.name});

  final String deviceId;
  final String name;
}

/// Direct, encrypted WebRTC links between two Looper Music phones, with no
/// server: no signaling, STUN or TURN. The offer and answer carry every
/// address and travel as invite and reply codes (see ConnectDirectLinks).
class ConnectRtcTransport {
  ConnectRtcTransport._();

  static final ConnectRtcTransport instance = ConnectRtcTransport._();

  /// How long the inviting side keeps trying once it has the reply: the other
  /// person may still have their chat app in front.
  static const _openTimeout = Duration(minutes: 3);

  final Map<String, ConnectRtcSession> _sessions = {};
  final Map<String, _RtcAttempt> _attempts = {};
  HttpServer? _proxy;

  /// A link opened, on either side.
  void Function(ConnectRtcPeer peer, ConnectRtcSession session)? onSession;

  int get proxyPort => _proxy?.port ?? 0;

  Future<void> start() async {
    if (_proxy != null) return;
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    _proxy = server;
    server.listen((request) => unawaited(_serveProxy(request)));
  }

  Future<void> stop() async {
    for (final sid in _attempts.keys.toList()) {
      await cancel(sid);
    }
    for (final session in _sessions.values.toList()) {
      await session.close();
    }
    _sessions.clear();
    final proxy = _proxy;
    _proxy = null;
    await proxy?.close(force: true);
  }

  ConnectRtcSession? sessionFor(String deviceId) {
    final session = _sessions[deviceId];
    return session != null && session.isOpen ? session : null;
  }

  /// Inviting side: an offer with all of this phone's addresses in it.
  Future<String> createOffer(String sid, {required Duration lifetime}) async {
    await start();
    final attempt = _RtcAttempt(sid);
    _attempts[sid] = attempt;
    try {
      final pc = await _newPeerConnection(attempt);
      for (final label in const ['connect', 'media']) {
        attempt.addChannel(
          await _step(
            'opening the $label channel',
            pc.createDataChannel(label, RTCDataChannelInit()..ordered = true),
          ),
        );
      }
      await _step(
        'making the invite',
        pc.createOffer().then(pc.setLocalDescription),
      );
      final sdp = await _gatheredSdp(attempt);
      _abortAfter(attempt, lifetime);
      return sdp;
    } catch (error) {
      await cancel(sid);
      rethrow;
    }
  }

  /// Inviting side: takes the reply's answer and waits for the link.
  Future<void> acceptAnswer(
    String sid,
    ConnectRtcPeer peer,
    String sdp,
  ) async {
    final attempt = _attempts[sid];
    if (attempt == null) throw StateError('That invite is no longer active.');
    attempt
      ..peer = peer
      ..remoteSdp = sdp;
    _abortAfter(attempt, _openTimeout);
    try {
      await _step(
        'reading the reply',
        attempt.pc!.setRemoteDescription(RTCSessionDescription(sdp, 'answer')),
      );
    } catch (_) {
      await cancel(sid);
      rethrow;
    }
    _keepCalling(attempt, sdp);
    return attempt.done.future;
  }

  /// Joining side: answers an offer and starts calling the other phone.
  /// [beforeOpen] runs once the link is up, before anyone can use it.
  Future<({String sdp, Future<void> opened})> answerOffer(
    String sid,
    ConnectRtcPeer peer,
    String offerSdp, {
    required Duration lifetime,
    required Future<void> Function() beforeOpen,
  }) async {
    await start();
    await cancel(sid);
    final attempt = _RtcAttempt(sid)
      ..peer = peer
      ..remoteSdp = offerSdp
      ..beforeOpen = beforeOpen;
    _attempts[sid] = attempt;
    try {
      final pc = await _newPeerConnection(attempt);
      await _step(
        'reading the invite',
        pc.setRemoteDescription(RTCSessionDescription(offerSdp, 'offer')),
      );
      await _step(
        'answering the invite',
        pc.createAnswer().then(pc.setLocalDescription),
      );
      final sdp = await _gatheredSdp(attempt);
      _abortAfter(attempt, lifetime);
      _keepCalling(attempt, offerSdp);
      return (sdp: sdp, opened: attempt.done.future);
    } catch (error) {
      await cancel(sid);
      rethrow;
    }
  }

  Future<void> cancel(String sid) async {
    await _attempts.remove(sid)?.abort('The link was cancelled.');
  }

  /// This phone's own WebRTC address for [sid], for the tunnel.
  ({InternetAddress address, int port})? localUdpCandidate(String sid) {
    final all = udpHostCandidates(_attempts[sid]?.localSdp ?? '');
    return all
            .where((c) => c.address.type == InternetAddressType.IPv4)
            .firstOrNull ??
        all.firstOrNull;
  }

  Future<void> addRemoteAddress(
    String sid,
    InternetAddress address,
    int port,
  ) async {
    await _attempts[sid]?.pc?.addCandidate(
      RTCIceCandidate(
        'candidate:1 1 udp 1 ${address.address} $port typ host',
        '0',
        0,
      ),
    );
  }

  /// WebRTC's native side sometimes never answers. Waiting on it without a
  /// limit left the screen loading forever, with nothing in the log.
  static Future<T> _step<T>(String what, Future<T> work) async {
    final clock = Stopwatch()..start();
    final result = await work.timeout(
      const Duration(seconds: 12),
      onTimeout: () => throw StateError(
        'Looper got stuck $what. Close Looper on this phone, open it again '
        'and send a new invite.',
      ),
    );
    LoggerHelper.record(
      'Connect internet link: $what took ${clock.elapsedMilliseconds} ms',
    );
    return result;
  }

  /// What both phones' networks allow, once each has the other's code.
  ({ConnectAddresses mine, ConnectAddresses theirs})? routesOf(String sid) =>
      _attempts[sid]?.routes;

  Future<RTCPeerConnection> _newPeerConnection(_RtcAttempt attempt) async {
    final pc = await _step(
      'starting WebRTC',
      createPeerConnection({
        'iceServers': <Map<String, dynamic>>[],
        'sdpSemantics': 'unified-plan',
        'bundlePolicy': 'max-bundle',
        // Keeps a link alive from Wi-Fi to mobile data and back: WebRTC then
        // calls the other phone from the new network by itself.
        'continualGatheringPolicy': 'gather_continually',
      }),
    );
    attempt.pc = pc;
    pc.onIceGatheringState = (state) {
      if (state == RTCIceGatheringState.RTCIceGatheringStateComplete &&
          !attempt.gathered.isCompleted) {
        attempt.gathered.complete();
      }
    };
    // Gathering continually never reports "complete". Without STUN every
    // address is known at once, so a second of silence means that was all.
    pc.onIceCandidate = (candidate) {
      // Too late for the code: sent over the link once it is open.
      if (attempt.gathered.isCompleted) {
        if (attempt.lateCandidates.length == 12) {
          attempt.lateCandidates.removeAt(0);
        }
        attempt.lateCandidates.add(candidate.candidate);
        return;
      }
      attempt.quiet?.cancel();
      attempt.quiet = Timer(const Duration(seconds: 1), () {
        if (!attempt.gathered.isCompleted) attempt.gathered.complete();
      });
    };
    pc.onIceConnectionState = (state) =>
        LoggerHelper.write('Connect internet link: ${state.name}');
    pc.onDataChannel = attempt.addChannel;
    // A "failed" state isn't final here: the other phone may not have the
    // reply yet. _keepCalling retries until the attempt's own time is up.
    attempt.onReady = (control, media) =>
        unawaited(_adopt(attempt, control, media));
    return pc;
  }

  Future<String> _gatheredSdp(_RtcAttempt attempt) async {
    await attempt.gathered.future.timeout(
      const Duration(seconds: 5),
      onTimeout: () {
        if (!attempt.gathered.isCompleted) attempt.gathered.complete();
      },
    );
    attempt.quiet?.cancel();
    final sdp = (await _step(
      'reading the local network addresses',
      attempt.pc!.getLocalDescription(),
    ))?.sdp;
    if (sdp == null || udpHostCandidates(sdp).isEmpty) {
      throw StateError('No network. Turn on mobile data or Wi-Fi.');
    }
    LoggerHelper.record(
      'Connect internet link: this phone has ${ConnectAddresses.ofSdp(sdp)}',
    );
    return attempt.localSdp = slimSdp(sdp);
  }

  void _abortAfter(_RtcAttempt attempt, Duration after) {
    if (attempt._adopted || attempt.done.isCompleted) return;
    attempt.deadline?.cancel();
    attempt.deadline = Timer(after, () {
      if (identical(_attempts[attempt.sid], attempt)) {
        _attempts.remove(attempt.sid);
      }
      unawaited(
        attempt.abort(
          'The phones could not reach each other. Both networks need IPv6, or '
          'one phone must be reachable from outside. Try switching between '
          'mobile data and Wi-Fi.',
        ),
      );
    });
  }

  /// WebRTC stops calling an address that stays silent for some seconds, but
  /// a firewall only lets the other phone in while we call out. Offering the
  /// addresses again makes it call again, but only under a new foundation:
  /// WebRTC ignores a candidate it already had.
  void _keepCalling(_RtcAttempt attempt, String remoteSdp) {
    if (attempt._adopted || attempt.done.isCompleted) return;
    final routes = attempt.routes = (
      mine: ConnectAddresses.ofSdp(attempt.localSdp),
      theirs: ConnectAddresses.ofSdp(remoteSdp),
    );
    LoggerHelper.record(
      'Connect internet link: calling. Here ${routes.mine}; there '
      '${routes.theirs}; a way through: ${routes.mine.canReach(routes.theirs)}',
    );
    final candidates = [
      for (final line in remoteSdp.split(RegExp(r'\r?\n')))
        if (line.startsWith('a=candidate:'))
          line.substring(line.indexOf(' ')),
    ];
    var round = 0;
    attempt.retry?.cancel();
    attempt.retry = Timer.periodic(const Duration(seconds: 5), (_) async {
      round++;
      for (final (i, candidate) in candidates.indexed) {
        try {
          await attempt.pc?.addCandidate(
            RTCIceCandidate('candidate:${round * 100 + i}$candidate', '0', 0),
          );
        } catch (_) {}
      }
    });
  }

  Future<void> _adopt(
    _RtcAttempt attempt,
    RTCDataChannel control,
    RTCDataChannel media,
  ) async {
    final peer = attempt.peer;
    if (peer == null) return;
    // Created first: it holds messages until someone listens.
    final session = ConnectRtcSession._(
      deviceId: peer.deviceId,
      pc: attempt.pc!,
      control: control,
      media: media,
      remoteSdp: attempt.remoteSdp,
    );
    attempt.lateCandidates.forEach(session._roaming.found);
    attempt.stopTimers();
    try {
      await attempt.beforeOpen?.call();
    } catch (error) {
      await session.close();
      _attempts.remove(attempt.sid);
      if (!attempt.done.isCompleted) attempt.done.completeError(error);
      return;
    }
    final previous = _sessions[peer.deviceId];
    _sessions[peer.deviceId] = session;
    if (previous != null) unawaited(previous.close());
    session._onClosed = () {
      if (identical(_sessions[peer.deviceId], session)) {
        _sessions.remove(peer.deviceId);
      }
    };
    _attempts.remove(attempt.sid);
    LoggerHelper.write('Connect internet link open to ${peer.name}');
    onSession?.call(peer, session);
    if (!attempt.done.isCompleted) attempt.done.complete();
  }

  // --- Media over the link ---------------------------------------------

  /// Rewrites another device's Wi-Fi share URLs (http://192.168.x.x:port/
  /// media/...) to this device's loopback proxy, which fetches the bytes
  /// through the WebRTC link from [deviceId].
  String rewriteMediaUrls(String deviceId, String encodedMessage) {
    final port = proxyPort;
    if (port == 0 || !encodedMessage.contains('/media/')) return encodedMessage;
    final via = Uri.encodeQueryComponent(deviceId);
    return encodedMessage.replaceAllMapped(
      RegExp(r'http://(?:\d{1,3}\.){3}\d{1,3}:\d{1,5}(/media/[A-Za-z0-9]+/[^"?\\]*)'),
      (m) => 'http://127.0.0.1:$port${m[1]}?via=$via',
    );
  }

  Future<void> _serveProxy(HttpRequest request) async {
    try {
      final via = request.uri.queryParameters['via'];
      final session = via == null ? null : sessionFor(via);
      if (session == null || !request.uri.path.startsWith('/media/')) {
        request.response.statusCode = HttpStatus.notFound;
        await request.response.close();
        return;
      }
      await session.media.proxy(request);
    } catch (_) {
      try {
        await request.response.close();
      } catch (_) {}
    }
  }
}

class _RtcAttempt {
  _RtcAttempt(this.sid) {
    // Failing before anyone waits isn't an unhandled error.
    done.future.ignore();
  }

  final String sid;
  final Completer<void> done = Completer<void>();
  final Completer<void> gathered = Completer<void>();
  ConnectRtcPeer? peer;
  Future<void> Function()? beforeOpen;
  RTCPeerConnection? pc;
  String localSdp = '';
  String remoteSdp = '';

  /// Addresses this phone got after its code was made.
  final List<String?> lateCandidates = [];
  ({ConnectAddresses mine, ConnectAddresses theirs})? routes;
  Timer? deadline;
  Timer? retry;
  Timer? quiet;
  RTCDataChannel? _control;
  RTCDataChannel? _media;
  bool _adopted = false;
  void Function(RTCDataChannel control, RTCDataChannel media)? onReady;

  void addChannel(RTCDataChannel channel) {
    if (channel.label == 'connect') _control = channel;
    if (channel.label == 'media') _media = channel;
    void check() {
      final control = _control;
      final media = _media;
      if (_adopted || control == null || media == null) return;
      if (control.state == RTCDataChannelState.RTCDataChannelOpen &&
          media.state == RTCDataChannelState.RTCDataChannelOpen) {
        _adopted = true;
        onReady?.call(control, media);
      }
    }

    channel.onDataChannelState = (_) => check();
    check();
  }

  void stopTimers() {
    deadline?.cancel();
    retry?.cancel();
    quiet?.cancel();
  }

  Future<void> abort(String reason) async {
    stopTimers();
    if (!done.isCompleted) done.completeError(StateError(reason));
    if (_adopted) return;
    // Not awaited: a stuck WebRTC doesn't answer this either.
    unawaited(pc?.close().catchError((Object _) {}));
  }
}

/// One internet link, shaped like the Wi-Fi WebSocket session so the rest of
/// Connect (sync, remote control, handoff, artwork, lyrics) uses it as is.
class ConnectRtcSession implements ConnectSessionChannel {
  ConnectRtcSession._({
    required this.deviceId,
    required this.pc,
    required this.control,
    required RTCDataChannel media,
    required String remoteSdp,
  }) {
    _roaming = ConnectRoaming(
      remoteSdp: remoteSdp,
      send: _queue,
      call: (candidate) => pc.addCandidate(RTCIceCandidate(candidate, '0', 0)),
    );
    pc.onIceCandidate = (candidate) => _roaming.found(candidate.candidate);
    this.media = ConnectRtcMediaLink._(media, () => onHeard?.call());
    control.onMessage = _onControl;
    control.onDataChannelState = (state) {
      if (state == RTCDataChannelState.RTCDataChannelClosed) {
        if (_open) {
          LoggerHelper.write(
            'Connect internet link: closed by the other device',
          );
        }
        unawaited(close());
      }
    };
    pc.onConnectionState = (state) {
      switch (state) {
        case RTCPeerConnectionState.RTCPeerConnectionStateClosed:
          unawaited(close());
        case RTCPeerConnectionState.RTCPeerConnectionStateFailed:
          // Comes at once when the only network is gone, before the next one
          // is up, so it isn't final. Shorter than below: relinking is next.
          _roaming.lost();
          if (_disconnectTimer?.isActive ?? false) return;
          _disconnectTimer = Timer(const Duration(seconds: 10), giveUp);
        case RTCPeerConnectionState.RTCPeerConnectionStateDisconnected:
          // Often recovers (network switch): Android needs some seconds to
          // bring up mobile data after Wi-Fi is gone.
          _disconnectTimer?.cancel();
          _roaming.lost();
          _disconnectTimer = Timer(const Duration(seconds: 20), giveUp);
        case RTCPeerConnectionState.RTCPeerConnectionStateConnected:
          _disconnectTimer?.cancel();
          _roaming.settled();
        default:
          break;
      }
    };
  }

  static const _chunk = 15000;

  final String deviceId;
  final RTCPeerConnection pc;
  final RTCDataChannel control;
  late final ConnectRtcMediaLink media;
  late final ConnectRoaming _roaming;
  final StreamController<dynamic> _messages = StreamController<dynamic>();
  final Map<String, List<String?>> _fragments = {};
  Future<void> _sendTail = Future<void>.value();
  Timer? _disconnectTimer;
  bool _open = true;
  int _fragmentSeq = 0;
  void Function()? _onClosed;

  /// Anything arrived, even part of a message or of a song.
  void Function()? onHeard;

  /// Closed because the other phone went silent, not on purpose.
  bool get wasLost => _lost;
  bool _lost = false;

  void giveUp() {
    _lost = true;
    unawaited(close());
  }

  @override
  Stream<dynamic> get messages => _messages.stream;

  @override
  bool get isOpen =>
      _open && control.state == RTCDataChannelState.RTCDataChannelOpen;

  @override
  bool get isInternet => true;

  @override
  void add(Object? message) {
    if (!isOpen) return;
    final text = message is String ? message : jsonEncode(message);
    if (text.length <= _chunk) {
      _queue(text);
      return;
    }
    final id = '${++_fragmentSeq}';
    final count = (text.length / _chunk).ceil();
    for (var i = 0; i < count; i++) {
      final end = min(text.length, (i + 1) * _chunk);
      _queue('~$id|$i|$count|${text.substring(i * _chunk, end)}');
    }
  }

  void _queue(String text) {
    _sendTail = _sendTail
        .then((_) => control.send(RTCDataChannelMessage(text)))
        .catchError((Object _) {});
  }

  void _onControl(RTCDataChannelMessage message) {
    onHeard?.call();
    if (message.isBinary || _messages.isClosed) return;
    final text = message.text;
    if (_roaming.receive(text)) return;
    if (!text.startsWith('~')) {
      _messages.add(text);
      return;
    }
    final parts = text.split('|');
    if (parts.length < 4) return;
    final id = parts[0].substring(1);
    final index = int.tryParse(parts[1]);
    final count = int.tryParse(parts[2]);
    if (index == null || count == null || count > 400 || index >= count) return;
    final headerLength = parts[0].length + parts[1].length + parts[2].length + 3;
    final slots = _fragments.putIfAbsent(id, () => List<String?>.filled(count, null));
    if (slots.length != count) return;
    slots[index] = text.substring(headerLength);
    if (slots.every((s) => s != null)) {
      _fragments.remove(id);
      _messages.add(slots.join());
    }
    if (_fragments.length > 8) _fragments.remove(_fragments.keys.first);
  }

  @override
  Future<void> close([int? code, String? reason]) async {
    if (!_open) return;
    _open = false;
    _disconnectTimer?.cancel();
    _roaming.close();
    media._closeAll();
    _onClosed?.call();
    if (!_messages.isClosed) unawaited(_messages.close());
    try {
      await control.close();
    } catch (_) {}
    try {
      await pc.close();
    } catch (_) {}
  }
}

/// Streams shared song files over the link's `media` channel, with HTTP
/// Range support: the playing side's loopback proxy asks, the sharing side
/// reads from its own Wi-Fi share server and sends the bytes back.
class ConnectRtcMediaLink {
  ConnectRtcMediaLink._(this._channel, this._onHeard) {
    _channel.onMessage = _onMessage;
  }

  static const _chunk = 16 * 1024;
  static const _highWater = 1024 * 1024;

  final RTCDataChannel _channel;
  final void Function() _onHeard;
  final Map<int, _ProxyStream> _incoming = {};
  final Map<int, StreamSubscription<List<int>>> _outgoing = {};
  final HttpClient _client = HttpClient()
    ..connectionTimeout = const Duration(seconds: 10);
  int _nextId = 1;
  Future<void> _sendTail = Future<void>.value();

  Future<void> _send(RTCDataChannelMessage message) {
    final next = _sendTail.then((_) => _channel.send(message));
    _sendTail = next.catchError((Object _) {});
    return next;
  }

  /// Playing side: forwards [request] to the sharing device.
  Future<void> proxy(HttpRequest request) async {
    final id = _nextId++;
    final stream = _ProxyStream(request.response);
    _incoming[id] = stream;
    final range = request.headers.value(HttpHeaders.rangeHeader);
    await _send(
      RTCDataChannelMessage(
        jsonEncode({
          'op': 'get',
          'id': id,
          'path': request.uri.path,
          'range': ?range,
          'method': request.method,
        }),
      ),
    );
    unawaited(
      request.response.done.then((_) {}, onError: (Object _) {}).whenComplete(() {
        if (_incoming.remove(id) != null) {
          unawaited(
            _send(RTCDataChannelMessage(jsonEncode({'op': 'cancel', 'id': id})))
                .catchError((Object _) {}),
          );
        }
      }),
    );
    try {
      await stream.finished.future.timeout(const Duration(minutes: 30));
    } finally {
      _incoming.remove(id);
    }
  }

  void _onMessage(RTCDataChannelMessage message) {
    _onHeard();
    if (message.isBinary) {
      final data = message.binary;
      if (data.length < 4) return;
      final id = ByteData.sublistView(data, 0, 4).getUint32(0);
      _incoming[id]?.addBytes(Uint8List.sublistView(data, 4));
      return;
    }
    final Map<String, dynamic> m;
    try {
      final decoded = jsonDecode(message.text);
      if (decoded is! Map<String, dynamic>) return;
      m = decoded;
    } catch (_) {
      return;
    }
    final id = (m['id'] as num?)?.toInt();
    if (id == null) return;
    switch (m['op']) {
      case 'get':
        unawaited(_serve(id, m));
      case 'cancel':
        unawaited(_outgoing.remove(id)?.cancel());
      case 'head':
        _incoming[id]?.head(m);
      case 'end':
        _incoming.remove(id)?.end();
    }
  }

  /// Sharing side: reads the file from this device's own share server, so
  /// only tokens it handed out can be fetched.
  Future<void> _serve(int id, Map<String, dynamic> m) async {
    final path = m['path'];
    final port = ConnectMediaShare.instance.port;
    if (path is! String || !path.startsWith('/media/') || port == 0) {
      await _send(
        RTCDataChannelMessage(
          jsonEncode({'op': 'head', 'id': id, 'status': 404, 'headers': {}}),
        ),
      );
      await _send(RTCDataChannelMessage(jsonEncode({'op': 'end', 'id': id})));
      return;
    }
    try {
      final request = await (m['method'] == 'HEAD'
          ? _client.headUrl(Uri.parse('http://127.0.0.1:$port$path'))
          : _client.getUrl(Uri.parse('http://127.0.0.1:$port$path')));
      final range = m['range'];
      if (range is String) request.headers.set(HttpHeaders.rangeHeader, range);
      final response = await request.close();
      final headers = <String, String>{};
      for (final name in const [
        HttpHeaders.contentTypeHeader,
        HttpHeaders.contentLengthHeader,
        HttpHeaders.contentRangeHeader,
        HttpHeaders.acceptRangesHeader,
      ]) {
        final value = response.headers.value(name);
        if (value != null) headers[name] = value;
      }
      await _send(
        RTCDataChannelMessage(
          jsonEncode({
            'op': 'head',
            'id': id,
            'status': response.statusCode,
            'headers': headers,
          }),
        ),
      );
      final done = Completer<void>();
      late final StreamSubscription<List<int>> sub;
      sub = response.listen(
        (bytes) {
          sub.pause();
          unawaited(() async {
            try {
              for (var offset = 0; offset < bytes.length; offset += _chunk) {
                final end = min(bytes.length, offset + _chunk);
                final frame = Uint8List(4 + end - offset);
                ByteData.sublistView(frame, 0, 4).setUint32(0, id);
                frame.setRange(4, frame.length, bytes, offset);
                await _send(RTCDataChannelMessage.fromBinary(frame));
              }
              // Back-pressure: let the link drain before reading more.
              var buffered = await _channel.getBufferedAmount();
              while (buffered > _highWater && _outgoing.containsKey(id)) {
                await Future<void>.delayed(const Duration(milliseconds: 30));
                buffered = await _channel.getBufferedAmount();
              }
            } catch (_) {
              await sub.cancel();
              if (!done.isCompleted) done.complete();
              return;
            }
            if (_outgoing.containsKey(id)) sub.resume();
          }());
        },
        onDone: () {
          if (!done.isCompleted) done.complete();
        },
        onError: (Object _) {
          if (!done.isCompleted) done.complete();
        },
        cancelOnError: true,
      );
      _outgoing[id] = sub;
      await done.future;
    } catch (_) {
      // Fall through to end.
    } finally {
      _outgoing.remove(id);
      await _send(
        RTCDataChannelMessage(jsonEncode({'op': 'end', 'id': id})),
      ).catchError((Object _) {});
    }
  }

  void _closeAll() {
    for (final stream in _incoming.values) {
      stream.end();
    }
    _incoming.clear();
    for (final sub in _outgoing.values) {
      unawaited(sub.cancel());
    }
    _outgoing.clear();
    _client.close(force: true);
  }
}

class _ProxyStream {
  _ProxyStream(this.response);

  final HttpResponse response;
  final Completer<void> finished = Completer<void>();
  bool _headed = false;

  void head(Map<String, dynamic> m) {
    if (_headed) return;
    _headed = true;
    try {
      response.statusCode = (m['status'] as num?)?.toInt() ?? 502;
      final headers = m['headers'];
      if (headers is Map) {
        headers.forEach((key, value) {
          if (key is String && value is String) {
            response.headers.set(key, value);
          }
        });
      }
    } catch (_) {}
  }

  void addBytes(Uint8List bytes) {
    if (!_headed) head(const {'status': 200});
    try {
      response.add(bytes);
    } catch (_) {}
  }

  void end() {
    if (finished.isCompleted) return;
    if (!_headed) head(const {'status': 502});
    unawaited(response.close().then((_) {}, onError: (Object _) {}));
    finished.complete();
  }
}
