import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:crypto/crypto.dart' as crypto;

/// Codes two phones exchange in any chat to link over the internet without a
/// server. Both are plain text (`looper://connect/join?d=...` and
/// `looper://connect/reply?d=...`) and are found inside a whole pasted
/// message.
final _codePattern = RegExp(
  r'looper://connect/(join|reply)\?d=([A-Za-z0-9_-]{16,12000})',
);

/// First byte of every code; raise it when the layout below changes.
const _codeVersion = 3;

/// The codes are packed binary, not JSON: a chat message with a 1500-letter
/// link in it looks broken.
class _Writer {
  final BytesBuilder _out = BytesBuilder()..addByte(_codeVersion);

  void byte(int value) => _out.addByte(value);

  void port(int value) => _out
    ..addByte(value >> 8)
    ..addByte(value & 0xff);

  /// Length and kind, then the bytes. Base64 and UUID text goes as the bytes
  /// it stands for.
  void text(String value) {
    var kind = 0;
    List<int> bytes = utf8.encode(value);
    for (final k in const [1, 2, 3]) {
      final raw = _rawOf(value, k);
      if (raw != null && raw.length < bytes.length) {
        kind = k;
        bytes = raw;
      }
    }
    _varint(bytes.length << 2 | kind);
    _out.add(bytes);
  }

  void bytes(List<int> value) {
    _varint(value.length);
    _out.add(value);
  }

  void _varint(int value) {
    while (value > 0x7f) {
      _out.addByte(value & 0x7f | 0x80);
      value >>= 7;
    }
    _out.addByte(value);
  }

  void address(InternetAddress value) => _out
    ..addByte(value.rawAddress.length)
    ..add(value.rawAddress);

  String get code => base64Url.encode(_out.toBytes()).replaceAll('=', '');
}

/// Reads what [_Writer] wrote; throws on anything cut short.
class _Reader {
  _Reader(this._bytes) {
    if (byte() != _codeVersion) throw const FormatException('Code version');
  }

  final Uint8List _bytes;
  int _at = 0;

  bool get isDone => _at == _bytes.length;

  int byte() => _bytes[_at++];

  int port() => byte() << 8 | byte();

  Uint8List _take(int length) {
    final part = Uint8List.sublistView(_bytes, _at, _at + length);
    _at += length;
    return part;
  }

  int _varint() {
    var value = 0;
    for (var shift = 0; ; shift += 7) {
      if (shift > 21) throw const FormatException('Length');
      final next = byte();
      value |= (next & 0x7f) << shift;
      if (next < 0x80) return value;
    }
  }

  String text() {
    final head = _varint();
    return _textOf(_take(head >> 2), head & 3);
  }

  Uint8List bytes() => _take(_varint());

  InternetAddress address([int? length]) =>
      InternetAddress.fromRawAddress(_take(length ?? byte()));
}

String _textOf(List<int> bytes, int kind) {
  switch (kind) {
    case 1:
      return base64Url.encode(bytes).replaceAll('=', '');
    case 2:
      return base64Encode(bytes);
    case 3:
      final hex = [
        for (final b in bytes) b.toRadixString(16).padLeft(2, '0'),
      ].join();
      return '${hex.substring(0, 8)}-${hex.substring(8, 12)}-'
          '${hex.substring(12, 16)}-${hex.substring(16, 20)}-'
          '${hex.substring(20)}';
    default:
      return utf8.decode(bytes);
  }
}

/// The bytes [value] stands for as [kind], if they give the same text back.
List<int>? _rawOf(String value, int kind) {
  try {
    final List<int> raw;
    if (kind == 3) {
      final hex = value.replaceAll('-', '');
      if (value.length != 36 || hex.length != 32) return null;
      raw = [
        for (var i = 0; i < 32; i += 2)
          int.parse(hex.substring(i, i + 2), radix: 16),
      ];
    } else {
      raw = base64.decode(base64.normalize(value));
    }
    return _textOf(raw, kind) == value ? raw : null;
  } on FormatException {
    return null;
  }
}

T? _unpack<T>(String text, String kind, T? Function(_Reader reader) read) {
  final match = _codePattern.firstMatch(text);
  if (match == null || match.group(1) != kind) return null;
  try {
    final reader = _Reader(
      base64Url.decode(base64Url.normalize(match.group(2)!)),
    );
    final value = read(reader);
    return reader.isDone ? value : null;
  } catch (_) {
    return null; // Cut short, damaged, or not a code of ours.
  }
}

/// What nearly every SDP contains; both phones know it, so the code only
/// carries what differs. Changing it needs a new [_codeVersion].
final _sdpZlib = ZLibCodec(
  level: 9,
  // Not raw: Dart ignores the dictionary then.
  dictionary: ascii.encode(
    'a=candidate: 1 udp 2122260223 2122194687 2122129151 2122063615 '
    '192.168.1.10.0.0. 2401:4900:2409:40 typ host generation 0 '
    'network-id 1 network-id 2 network-id 3 network-id 4 network-cost 10\r\n'
    'network-cost 900\r\nv=0\r\no=- 2 IN IP4 127.0.0.1\r\ns=-\r\nt=0 0\r\n'
    'a=group:BUNDLE 0\r\na=extmap-allow-mixed\r\na=msid-semantic: WMS\r\n'
    'm=application 9 UDP/DTLS/SCTP webrtc-datachannel\r\nc=IN IP4 0.0.0.0\r\n'
    'a=ice-ufrag:\r\na=ice-pwd:\r\na=ice-options:trickle renomination\r\n'
    'a=fingerprint:sha-256 \r\na=setup:active\r\na=setup:actpass\r\n'
    'a=mid:0\r\na=sctp-port:5000\r\na=max-message-size:262144\r\n',
  ),
);
final _fingerprint = RegExp(
  r'(?<=^a=fingerprint:sha-256 )(?:[0-9A-F]{2}:){31}[0-9A-F]{2}(?=\r?$)',
  multiLine: true,
);

/// Writes [sdp] so the other phone gets WebRTC's own text back, letter for
/// letter. An earlier version rebuilt it from a few fields, and real phones
/// stopped linking.
void _writeSdp(_Writer w, String sdp) {
  // The hash is random: as text it would take twice its 32 bytes.
  final hash = _fingerprint.stringMatch(sdp);
  if (hash == null) throw const FormatException('SDP fingerprint');
  for (final hex in hash.split(':')) {
    w.byte(int.parse(hex, radix: 16));
  }
  w.bytes(_sdpZlib.encode(utf8.encode(sdp.replaceFirst(hash, '#'))));
}

String _readSdp(_Reader r) {
  final hash = [
    for (final b in r._take(32)) b.toRadixString(16).padLeft(2, '0'),
  ].join(':').toUpperCase();
  final raw = _sdpZlib.decode(r.bytes());
  if (raw.length > 32 * 1024) throw const FormatException('SDP size');
  final sdp = utf8
      .decode(raw)
      .replaceFirst('a=fingerprint:sha-256 #', 'a=fingerprint:sha-256 $hash');
  if (!_fingerprint.hasMatch(sdp)) throw const FormatException('SDP');
  return sdp;
}

/// Whether [text] holds a code at all, even one that can't be read.
bool hasDirectCode(String text) => _codePattern.hasMatch(text);

bool _isKey(Object? value) {
  if (value is! String || value.length > 64) return false;
  try {
    return base64Decode(value).length == 32;
  } on FormatException {
    return false;
  }
}

String? _text(Object? value, int max) =>
    value is String && value.isNotEmpty && value.length <= max ? value : null;

/// The inviting phone's half: who it is, where it may be reachable, its WebRTC
/// offer and a one-time secret.
class ConnectDirectInvite {
  const ConnectDirectInvite({
    required this.sid,
    required this.token,
    required this.deviceId,
    required this.name,
    required this.platform,
    required this.publicKeyBase64,
    required this.exchangeKeyBase64,
    required this.sdp,
    this.endpoints = const [],
  });

  final String sid;
  final String token;
  final String deviceId;
  final String name;
  final String platform;
  final String publicKeyBase64;
  final String exchangeKeyBase64;
  final String sdp;

  /// `host:port` / `[ipv6]:port` addresses of the inviting phone's listener.
  final List<String> endpoints;

  String toLink() {
    final w = _Writer()
      ..text(sid)
      ..text(token)
      ..text(deviceId)
      ..text(name)
      ..text(platform)
      ..text(publicKeyBase64)
      ..text(exchangeKeyBase64);
    _writeSdp(w, sdp);
    // Endpoints are mostly addresses the SDP already has: point at those.
    final known = [for (final c in udpHostCandidates(sdp)) c.address.address];
    final targets = endpoints.map(parseEndpoint).nonNulls.take(6).toList();
    w.byte(targets.length);
    for (final (:host, :port) in targets) {
      final address = InternetAddress.tryParse(host);
      final index = known.indexOf(address?.address ?? '');
      if (index >= 0 && index < 256 - _knownAddress) {
        w.byte(_knownAddress + index);
      } else if (address != null) {
        w.address(address);
      } else {
        w
          ..byte(0)
          ..text(host);
      }
      w.port(port);
    }
    return 'looper://connect/join?d=${w.code}';
  }

  /// Endpoint tags: 0 a host name, 4 or 16 an address of that many bytes,
  /// from here on the SDP's candidate of that index.
  static const _knownAddress = 32;

  static ConnectDirectInvite? tryParse(String text) =>
      _unpack(text, 'join', (r) {
        final sid = _text(r.text(), 64);
        final token = _text(r.text(), 64);
        final id = _text(r.text(), 128);
        final name = _text(r.text(), 100);
        final platform = _text(r.text(), 40);
        final key = r.text();
        final exchangeKey = r.text();
        final sdp = _readSdp(r);
        final known = udpHostCandidates(sdp);
        final endpoints = <String>[];
        for (var left = r.byte(); left > 0; left--) {
          final tag = r.byte();
          final host = tag == 0
              ? r.text()
              : tag >= _knownAddress
              ? known[tag - _knownAddress].address.address
              : r.address(tag).address;
          final endpoint = formatEndpoint(host, r.port());
          if (parseEndpoint(endpoint) != null) endpoints.add(endpoint);
        }
        if (sid == null || token == null || id == null) return null;
        if (!_isKey(key) || !_isKey(exchangeKey)) return null;
        return ConnectDirectInvite(
          sid: sid,
          token: token,
          deviceId: id,
          name: name ?? 'Looper device',
          platform: platform ?? 'unknown',
          publicKeyBase64: key,
          exchangeKeyBase64: exchangeKey,
          sdp: sdp,
          endpoints: endpoints.take(6).toList(),
        );
      });
}

/// The joining phone's answer. [signature] proves its identity and [mac] that
/// it holds the invite; both cover the SDP, so nobody in between can swap in
/// another WebRTC fingerprint.
class ConnectDirectReply {
  const ConnectDirectReply({
    required this.sid,
    required this.deviceId,
    required this.name,
    required this.platform,
    required this.publicKeyBase64,
    required this.exchangeKeyBase64,
    required this.nonce,
    required this.sdp,
    required this.signature,
    required this.mac,
  });

  final String sid;
  final String deviceId;
  final String name;
  final String platform;
  final String publicKeyBase64;
  final String exchangeKeyBase64;
  final String nonce;
  final String sdp;
  final String signature;
  final String mac;

  String toLink() {
    final w = _Writer()
      ..text(sid)
      ..text(deviceId)
      ..text(name)
      ..text(platform)
      ..text(publicKeyBase64)
      ..text(exchangeKeyBase64)
      ..text(nonce)
      ..text(signature)
      ..text(mac);
    _writeSdp(w, sdp);
    return 'looper://connect/reply?d=${w.code}';
  }

  static ConnectDirectReply? tryParse(String text) =>
      _unpack(text, 'reply', (r) {
        final sid = _text(r.text(), 64);
        final id = _text(r.text(), 128);
        final name = _text(r.text(), 100);
        final platform = _text(r.text(), 40);
        final key = r.text();
        final exchangeKey = r.text();
        final nonce = _text(r.text(), 64);
        final signature = _text(r.text(), 128);
        final mac = _text(r.text(), 64);
        final sdp = _readSdp(r);
        if (sid == null ||
            id == null ||
            nonce == null ||
            signature == null ||
            mac == null ||
            !_isKey(key) ||
            !_isKey(exchangeKey)) {
          return null;
        }
        return ConnectDirectReply(
          sid: sid,
          deviceId: id,
          name: name ?? 'Looper device',
          platform: platform ?? 'unknown',
          publicKeyBase64: key,
          exchangeKeyBase64: exchangeKey,
          nonce: nonce,
          sdp: sdp,
          signature: signature,
          mac: mac,
        );
      });

  static List<int> transcript({
    required ConnectDirectInvite invite,
    required String deviceId,
    required String name,
    required String platform,
    required String publicKeyBase64,
    required String exchangeKeyBase64,
    required String nonce,
    required String sdp,
  }) => utf8.encode(
    jsonEncode([
      'looper-direct-v1',
      invite.sid,
      invite.deviceId,
      invite.publicKeyBase64,
      invite.exchangeKeyBase64,
      invite.sdp,
      deviceId,
      name,
      platform,
      publicKeyBase64,
      exchangeKeyBase64,
      nonce,
      sdp,
    ]),
  );

  List<int> transcriptFor(ConnectDirectInvite invite) => transcript(
    invite: invite,
    deviceId: deviceId,
    name: name,
    platform: platform,
    publicKeyBase64: publicKeyBase64,
    exchangeKeyBase64: exchangeKeyBase64,
    nonce: nonce,
    sdp: sdp,
  );

  static String macFor(String token, List<int> transcript) => base64Encode(
    crypto.Hmac(
      crypto.sha256,
      utf8.encode('looper-direct-v1|$token'),
    ).convert(transcript).bytes,
  );

  bool macMatches(String token, List<int> transcript) {
    final expected = macFor(token, transcript);
    if (expected.length != mac.length) return false;
    var diff = 0;
    for (var i = 0; i < mac.length; i++) {
      diff |= expected.codeUnitAt(i) ^ mac.codeUnitAt(i);
    }
    return diff == 0;
  }
}

/// Splits `host:port` or `[ipv6]:port`.
({String host, int port})? parseEndpoint(String text) {
  final match = RegExp(
    r'^(?:\[([0-9A-Fa-f:]{2,45})\]|([A-Za-z0-9.-]{1,253})):(\d{1,5})$',
  ).firstMatch(text.trim());
  if (match == null) return null;
  final port = int.parse(match[3]!);
  if (port < 1 || port > 65535) return null;
  if (match[1] != null && InternetAddress.tryParse(match[1]!) == null) {
    return null;
  }
  return (host: match[1] ?? match[2]!, port: port);
}

String formatEndpoint(String host, int port) =>
    host.contains(':') ? '[$host]:$port' : '$host:$port';

/// Address and port of the UDP host candidates in an SDP.
List<({InternetAddress address, int port})> udpHostCandidates(String sdp) {
  final out = <({InternetAddress address, int port})>[];
  for (final match in RegExp(
    r'^a=candidate:\S+ 1 udp \d+ (\S+) (\d+) typ host',
    multiLine: true,
    caseSensitive: false,
  ).allMatches(sdp)) {
    final address = InternetAddress.tryParse(match[1]!);
    final port = int.parse(match[2]!);
    if (address != null && !address.isLoopback && port > 0 && port < 65536) {
      out.add((address: address, port: port));
    }
  }
  return out;
}

/// Globally routable IPv6 (2000::/3).
bool isGlobalIPv6(InternetAddress address) {
  if (address.type != InternetAddressType.IPv6) return false;
  final Uint8List raw = address.rawAddress;
  return raw[0] & 0xe0 == 0x20;
}
