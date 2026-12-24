import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:looper_player/core/utils/logger_helper.dart';
import 'package:looper_player/features/library/domain/models/models.dart';

import 'connect_direct_codes.dart';
import 'connect_direct_host.dart';
import 'connect_pairing_service.dart';
import 'connect_routes.dart';
import 'connect_rtc_transport.dart';
import 'connect_saved_links.dart';
import 'device_identity_service.dart';

/// A link this phone is joining: show [replyLink] unless [delivered] says the
/// inviting phone already got it.
class ConnectDirectJoin {
  const ConnectDirectJoin({
    required this.sid,
    required this.replyLink,
    required this.delivered,
    required this.opened,
  });

  final String sid;
  final String replyLink;

  /// True when the reply reached the inviting phone by itself.
  final Future<bool> delivered;

  /// Completes when the phones are linked (and paired).
  final Future<void> opened;
}

class _PendingInvite {
  _PendingInvite(this.invite, this.expiry, {this.relink, this.isQr = false});
  final ConnectDirectInvite invite;
  final Timer expiry;

  /// The saved phone this offer is for; nobody else may answer it.
  final TrustedDevice? relink;

  /// Shown as a QR on this screen, not sent to anyone.
  final bool isQr;
}

/// Internet links between two phones with no server in between.
///
/// The inviting phone makes an invite holding its WebRTC offer. The joining
/// phone answers it and first tries to hand the answer straight to the
/// inviting phone ("phone as server"). When mobile data or a router blocks
/// that, the answer is shown as a reply code to send back in the chat, and
/// then both phones call out to each other at once, which firewalls allow.
class ConnectDirectLinks {
  ConnectDirectLinks({required this.rtc}) {
    _host.onRelink = _acceptRelink;
    _host.onFetchInvite = (id) {
      for (final pending in _pending.values) {
        if (pending.relink != null) continue;
        if (ConnectShortInvite.idOf(pending.invite.token) == id) {
          return ConnectShortInvite.seal(pending.invite);
        }
      }
      return null;
    };
    _host.onReply = (text) async {
      final reply = ConnectDirectReply.tryParse(text);
      if (reply == null) return null;
      try {
        await acceptReply(reply);
        return reply.sid;
      } catch (error) {
        LoggerHelper.write('Connect direct reply refused', error);
        return null;
      }
    };
    _host.localCandidate = rtc.localUdpCandidate;
  }

  static const inviteLifetime = Duration(minutes: 30);
  static const _maxPending = 3;

  final ConnectRtcTransport rtc;
  final ConnectDirectHost _host = ConnectDirectHost();
  final ConnectPairingService _pairing = ConnectPairingService.instance;
  final DeviceIdentityService _identity = DeviceIdentityService.instance;
  final Random _random = Random.secure();
  final Map<String, _PendingInvite> _pending = {};
  final Set<ConnectUdpTunnel> _tunnels = {};

  /// Accepted invites whose link is still opening.
  final Set<String> _opening = {};

  bool get hasPendingInvite =>
      _pending.values.any((p) => p.relink == null && !p.isQr);

  /// Links the user is making right now, while they may be in their chat app.
  final Set<String> _userLinking = {};

  /// Looper must stay awake: an invite is out, or a link is being made.
  bool get isWaiting => hasPendingInvite || _userLinking.isNotEmpty;

  void _waitFor(String sid, Future<void> opened) {
    _userLinking.add(sid);
    onChanged?.call();
    unawaited(
      opened.then((_) {}, onError: (Object _) {}).whenComplete(() {
        _userLinking.remove(sid);
        onChanged?.call();
      }),
    );
  }

  bool isPending(String sid) => _pending.containsKey(sid);

  /// Phones to link again after a restart.
  final ConnectSavedLinks saved = ConnectSavedLinks();

  /// The paired device behind an id, and this phone's name; set by the runtime.
  Future<TrustedDevice?> Function(String deviceId)? findDevice;
  Future<String> Function()? localName;

  /// Saved phones being called right now.
  final Map<String, Future<bool>> _relinking = {};
  final Set<String> _seenRelinks = {};

  /// Called when invites come or go.
  void Function()? onChanged;

  /// `host[:port]` where a router forwards this phone's port; may be blank.
  String publicAddress = '';

  String _token(int bytes) => base64Url
      .encode(List.generate(bytes, (_) => _random.nextInt(256)))
      .replaceAll('=', '');

  Future<String> createInvite({required String name, bool isQr = false}) async {
    for (final MapEntry(:key, :value) in _pending.entries.toList()) {
      final same = value.relink == null && value.isQr == isQr;
      final count = _pending.values
          .where((p) => p.relink == null && p.isQr == isQr)
          .length;
      if (same && count >= (isQr ? 1 : _maxPending)) await _expire(key);
    }
    return (await _offer(name: name, isQr: isQr)).toLink();
  }

  Future<ConnectDirectInvite> _offer({
    required String name,
    bool isQr = false,
    TrustedDevice? relink,
  }) async {
    final lifetime = relink == null ? inviteLifetime : _relinkLifetime;
    final identity = await _identity.load();
    await _host.start();
    final sid = _token(6);
    try {
      final sdp = await rtc.createOffer(sid, lifetime: lifetime);
      final invite = ConnectDirectInvite(
        sid: sid,
        // One use, half an hour: 96 bits are plenty, and the link is shorter.
        token: _token(12),
        deviceId: identity.deviceId,
        name: name,
        platform: identity.platform,
        publicKeyBase64: identity.publicKeyBase64,
        exchangeKeyBase64: identity.exchangePublicKeyBase64,
        sdp: sdp,
        // A relink gets its reply in the same request.
        endpoints: relink == null
            ? slimEndpoints(await endpoints(), sdp)
            : const [],
        // Never seen by the user, and the other phone may be on an older build.
        compact: relink == null,
      );
      _pending[sid] = _PendingInvite(
        invite,
        Timer(lifetime, () => unawaited(_expire(sid))),
        relink: relink,
        isQr: isQr,
      );
      onChanged?.call();
      return invite;
    } catch (_) {
      await rtc.cancel(sid);
      await _stopHostIfIdle();
      rethrow;
    }
  }

  static const _relinkLifetime = Duration(seconds: 60);

  Future<List<String>> endpoints() =>
      _host.endpoints(publicAddress: publicAddress);

  /// Drops the invite behind a QR that is no longer on screen.
  Future<void> dropQrInvite() async {
    for (final MapEntry(:key, :value) in _pending.entries.toList()) {
      if (value.isQr) await _expire(key);
    }
  }

  /// Opens the listener while a saved phone may call, closes it otherwise.
  Future<void> updateListening() =>
      saved.activeIds.isEmpty ? _stopHostIfIdle() : _host.start();

  static List<int> _relinkText(String from, String to, int at, String invite) =>
      utf8.encode(jsonEncode(['looper-relink-v1', from, to, at, invite]));

  /// Calls a saved phone at its last known addresses and links again. False
  /// when it can't be reached or refuses, which is normal on mobile data.
  Future<bool> relink(TrustedDevice device) async {
    final id = device.deviceId;
    if (!saved.isActive(id)) return false;
    // Already calling: a tap on "Reconnect" waits for that call.
    return _relinking[id] ??= _relink(device).whenComplete(() {
      _relinking.remove(id);
    });
  }

  Future<bool> _relink(TrustedDevice device) async {
    final id = device.deviceId;
    String? sid;
    try {
      final endpoint = await firstReachableEndpoint(saved.endpointsOf(id));
      if (endpoint == null) return false;
      final local = await _identity.load();
      final invite = await _offer(name: await localName!(), relink: device);
      sid = invite.sid;
      final link = invite.toLink();
      final at = DateTime.now().millisecondsSinceEpoch;
      final route = await sendRelinkRequest(
        endpoint,
        jsonEncode({
          'from': local.deviceId,
          'at': at,
          'invite': link,
          'sig': base64Encode(
            await _identity.sign(_relinkText(local.deviceId, id, at, link)),
          ),
        }),
      );
      final reply = ConnectDirectReply.tryParse(route?.reply ?? '');
      if (route == null || reply == null) return false;
      final accepted = await acceptReply(reply);
      unawaited(
        _tunnelIfNeeded(sid, (
          host: route.host,
          port: route.port,
          tunnelKey: route.tunnelKey,
        ), accepted.opened),
      );
      await accepted.opened.timeout(_relinkLifetime);
      return true;
    } catch (error) {
      LoggerHelper.write('Connect relink to ${device.deviceName}', error);
      return false;
    } finally {
      if (sid != null) await _expire(sid); // Does nothing once it's open.
    }
  }

  /// A saved phone calls: checks who it is, then answers its offer.
  Future<({String sid, String reply})?> _acceptRelink(String text) async {
    try {
      final json = jsonDecode(text) as Map;
      final from = json['from'] as String;
      final at = json['at'] as int;
      final link = json['invite'] as String;
      final age = DateTime.now().millisecondsSinceEpoch - at;
      // Phone clocks differ a little; older requests may be replays.
      if (age.abs() > const Duration(minutes: 10).inMilliseconds) return null;
      if (!saved.isActive(from)) return null;
      final device = await findDevice!(from);
      final invite = ConnectDirectInvite.tryParse(link);
      if (device == null ||
          invite == null ||
          invite.deviceId != from ||
          invite.publicKeyBase64 != device.publicKeyBase64) {
        return null;
      }
      final local = await _identity.load();
      if (!await DeviceIdentityService.verifySignature(
        publicKeyBase64: device.publicKeyBase64,
        message: _relinkText(from, local.deviceId, at, link),
        signatureBytes: base64Decode(json['sig'] as String),
      )) {
        return null;
      }
      if (!_seenRelinks.add(invite.sid)) return null;
      if (_seenRelinks.length > 500) _seenRelinks.remove(_seenRelinks.first);
      // Both phones called at once: the lower id's call goes on.
      for (final MapEntry(:key, :value) in _pending.entries.toList()) {
        if (value.relink?.deviceId != from) continue;
        if (local.deviceId.compareTo(from) < 0) return null;
        await _expire(key);
      }
      final join = await this.join(
        invite,
        name: await localName!(),
        relink: true,
      );
      join.opened.ignore();
      return (sid: join.sid, reply: join.replyLink);
    } catch (error) {
      LoggerHelper.write('Connect relink refused', error);
      return null;
    }
  }

  Future<void> _expire(String sid) async {
    final pending = _pending.remove(sid);
    pending?.expiry.cancel();
    await rtc.cancel(sid);
    await _stopHostIfIdle();
    onChanged?.call();
  }

  Future<void> _stopHostIfIdle() async {
    if (_pending.isEmpty &&
        _opening.isEmpty &&
        !_host.hasTunnels &&
        saved.activeIds.isEmpty) {
      await _host.stop();
    }
  }

  /// Inviting side: checks a reply, pairs with its sender and starts linking.
  /// The returned future ends once the reply is accepted; [ConnectDirectAccept
  /// .opened] once the phones are linked.
  Future<ConnectDirectAccept> acceptReply(ConnectDirectReply reply) async {
    final pending = _pending[reply.sid];
    if (pending == null) {
      throw StateError(
        _opening.contains(reply.sid)
            ? 'Already linking with ${reply.name}.'
            : 'That invite was used, expired, or Looper was closed since. '
                  'Send a new invite.',
      );
    }
    final invite = pending.invite;
    final transcript = reply.transcriptFor(invite);
    if (reply.deviceId == invite.deviceId ||
        !reply.macMatches(invite.token, transcript)) {
      throw StateError('That reply does not belong to your invite.');
    }
    final known = pending.relink;
    if (known != null &&
        (reply.deviceId != known.deviceId ||
            reply.publicKeyBase64 != known.publicKeyBase64)) {
      throw StateError('That reply is from another device.');
    }
    // Single use: taken before anything async.
    _pending.remove(reply.sid);
    pending.expiry.cancel();
    _opening.add(reply.sid);
    onChanged?.call();
    try {
      final List<int> signature;
      try {
        signature = base64Decode(reply.signature);
      } on FormatException {
        throw StateError('That reply is damaged. Copy the whole message.');
      }
      if (!await DeviceIdentityService.verifySignature(
        publicKeyBase64: reply.publicKeyBase64,
        message: transcript,
        signatureBytes: signature,
      )) {
        throw StateError('That reply could not be verified.');
      }
      // A relink keeps the pairing as it is: were the link to fail halfway,
      // new keys on one side only would break Wi-Fi linking too.
      final device =
          known ??
          await _pairing.trustDirectDevice(
            deviceId: reply.deviceId,
            name: reply.name,
            platform: reply.platform,
            publicKeyBase64: reply.publicKeyBase64,
            exchangeKeyBase64: reply.exchangeKeyBase64,
            nonce: base64Url.decode(base64Url.normalize(reply.nonce)),
          );
      if (known == null) await saved.remember(reply.deviceId);
      final opened = rtc.acceptAnswer(
        reply.sid,
        ConnectRtcPeer(deviceId: reply.deviceId, name: reply.name),
        reply.sdp,
      );
      if (known == null) _waitFor(reply.sid, opened);
      unawaited(
        opened.then((_) {}, onError: (Object _) {}).whenComplete(() async {
          _opening.remove(reply.sid);
          await _stopHostIfIdle();
        }),
      );
      return ConnectDirectAccept(device: device, opened: opened);
    } catch (_) {
      _opening.remove(reply.sid);
      await rtc.cancel(reply.sid);
      await _stopHostIfIdle();
      rethrow;
    }
  }

  /// Joining side: answers [invite] and starts calling the other phone.
  Future<ConnectDirectJoin> join(
    ConnectDirectInvite invite, {
    required String name,
    bool relink = false,
  }) async {
    final identity = await _identity.load();
    if (invite.deviceId == identity.deviceId) {
      throw StateError('This is your own invite. Send it to the other phone.');
    }
    final peer = ConnectRtcPeer(deviceId: invite.deviceId, name: invite.name);
    final nonceBytes = List<int>.generate(32, (_) => _random.nextInt(256));
    // Unpadded, so the code can carry it as raw bytes.
    final nonce = base64Url.encode(nonceBytes).replaceAll('=', '');
    final sdp = await rtc.answerOffer(
      invite.sid,
      peer,
      invite.sdp,
      lifetime: relink ? _relinkLifetime : inviteLifetime,
      // Opening proves the other side accepted our reply: pair now.
      beforeOpen: () async {
        if (relink) return;
        await _pairing.trustDirectDevice(
          deviceId: invite.deviceId,
          name: invite.name,
          platform: invite.platform,
          publicKeyBase64: invite.publicKeyBase64,
          exchangeKeyBase64: invite.exchangeKeyBase64,
          nonce: nonceBytes,
        );
        await saved.remember(invite.deviceId);
      },
    );
    final transcript = ConnectDirectReply.transcript(
      invite: invite,
      deviceId: identity.deviceId,
      name: name,
      platform: identity.platform,
      publicKeyBase64: identity.publicKeyBase64,
      exchangeKeyBase64: identity.exchangePublicKeyBase64,
      nonce: nonce,
      sdp: sdp,
    );
    final replyLink = ConnectDirectReply(
      sid: invite.sid,
      deviceId: identity.deviceId,
      name: name,
      platform: identity.platform,
      publicKeyBase64: identity.publicKeyBase64,
      exchangeKeyBase64: identity.exchangePublicKeyBase64,
      nonce: nonce,
      sdp: sdp,
      signature: base64Encode(await _identity.sign(transcript)),
      mac: ConnectDirectReply.macFor(invite.token, transcript),
      compact: invite.compact,
    ).toLink();
    final opened = rtc.opened(invite.sid);
    if (!relink) _waitFor(invite.sid, opened);
    final delivered = deliverDirectReply(invite.endpoints, replyLink).then((
      route,
    ) {
      LoggerHelper.record(
        'Connect internet link: the other phone '
        '${route == null ? 'cannot be called directly, a reply code is needed' : 'took the reply directly'}',
      );
      if (route == null) return false;
      unawaited(_tunnelIfNeeded(invite.sid, route, opened));
      return true;
    });
    return ConnectDirectJoin(
      sid: invite.sid,
      replyLink: replyLink,
      delivered: delivered,
      opened: opened,
    );
  }

  /// Gives the direct route a few seconds, then adds the tunnel through the
  /// port that already worked for the reply.
  Future<void> _tunnelIfNeeded(
    String sid,
    ({String host, int port, String tunnelKey}) route,
    Future<void> opened,
  ) async {
    final linked = await Future.any([
      opened.then((_) => true, onError: (Object _) => true),
      Future<bool>.delayed(const Duration(seconds: 7), () => false),
    ]);
    if (linked) return;
    final local = rtc.localUdpCandidate(sid);
    if (local == null) return;
    try {
      final socket = await WebSocket.connect(
        Uri(
          scheme: 'ws',
          host: route.host,
          port: route.port,
          path: '/tunnel',
          queryParameters: {'key': route.tunnelKey},
        ).toString(),
      ).timeout(const Duration(seconds: 10));
      final tunnel = await ConnectUdpTunnel.open(socket, local.address);
      _tunnels.add(tunnel);
      unawaited(tunnel.done.whenComplete(() => _tunnels.remove(tunnel)));
      await rtc.addRemoteAddress(sid, local.address, tunnel.port);
    } catch (error) {
      LoggerHelper.write('Connect tunnel failed', error);
    }
  }

  Future<void> cancelJoin(String sid) => rtc.cancel(sid);

  Future<void> stop() async {
    for (final sid in _pending.keys.toList()) {
      await _expire(sid);
    }
    _opening.clear();
    for (final tunnel in _tunnels.toList()) {
      await tunnel.close();
    }
    _tunnels.clear();
    await _host.stop();
  }
}

class ConnectDirectAccept {
  const ConnectDirectAccept({required this.device, required this.opened});

  final TrustedDevice device;
  final Future<void> opened;
}
