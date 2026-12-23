import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:crypto/crypto.dart' as crypto;

/// Codes two phones exchange in any chat to link over the internet without a
/// server. Both are plain text (`looper://connect/j?...` and
/// `looper://connect/r?...`, longer in version 3) and are found inside a whole pasted
/// message.
final _codePattern = RegExp(
  r'looper://connect/(?:(join|reply)\?d=|([jr])\?)([A-Za-z0-9_-]{16,12000})',
);

/// First byte of every code; raise it when the layout below changes.
/// Version 3 is still read, and written for paired phones that may run an
/// older build (a relink, and the reply to a version 3 invite).
const _codeVersion = 4;
const _oldCodeVersion = 3;

/// The codes are packed binary, not JSON: a chat message with a 1500-letter
/// link in it looks broken.
class _Writer {
  _Writer({this.compact = true}) {
    byte(compact ? _codeVersion : _oldCodeVersion);
  }

  final bool compact;
  final BytesBuilder _out = BytesBuilder();

  void byte(int value) => _out.addByte(value);

  void port(int value) => _out
    ..addByte(value >> 8)
    ..addByte(value & 0xff);

  /// Length and kind, then the bytes. Base64 and UUID text goes as the bytes
  /// it stands for.
  void text(String value) {
    if (compact && value == 'android') return byte(_androidText);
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

  String link(String kind) => compact
      ? 'looper://connect/${kind[0]}?$code'
      : 'looper://connect/$kind?d=$code';
}

/// "android" in one byte: base64 text of no length, which nothing else makes.
const _androidText = 1;

/// Reads what [_Writer] wrote; throws on anything cut short.
class _Reader {
  _Reader(this._bytes) {
    final version = byte();
    compact = version == _codeVersion;
    if (!compact && version != _oldCodeVersion) {
      throw const FormatException('Code version');
    }
  }

  late final bool compact;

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
    if (compact && head == _androidText) return 'android';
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
  if (match == null || (match[1] ?? match[2])![0] != kind[0]) return null;
  try {
    final reader = _Reader(
      base64Url.decode(base64Url.normalize(match[3]!)),
    );
    final value = read(reader);
    return reader.isDone ? value : null;
  } catch (_) {
    return null; // Cut short, damaged, or not a code of ours.
  }
}

/// What nearly every SDP contains; both phones know it, so the code only
/// carries what differs. Changing it needs a new [_codeVersion]. This one is
/// for text as it is; [_packedZlib] is for text without its values.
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
final _packedZlib = ZLibCodec(
  level: 9,
  dictionary: ascii.encode(
    ' tcp 1518280447 1518214911 \x04 9 typ host tcptype active generation 0 '
    'network-id 4 network-id 3 network-cost 900 network-cost 50\r\n'
    'a=candidate:\x02 1 udp 2122063615 \x06 \x01 typ host generation 0 '
    'network-id 3\r\na=candidate:\x02 1 udp 2122129151 \x04 \x01 typ host '
    'generation 0 network-id 2 network-cost 10\r\n'
    'a=candidate:\x02 1 udp 2122194687 \x05 \x01 typ host generation 0 '
    'network-id 2 network-cost 10\r\n'
    'v=0\r\no=- \x03 2 IN IP4 127.0.0.1\r\ns=-\r\nt=0 0\r\n'
    'a=group:BUNDLE 0\r\na=extmap-allow-mixed\r\na=msid-semantic: WMS\r\n'
    'm=application 9 UDP/DTLS/SCTP webrtc-datachannel\r\nc=IN IP4 0.0.0.0\r\n'
    'a=candidate:\x02 1 udp 2122260223 \x04 \x01 typ host generation 0 '
    'network-id 1 network-cost 10\r\n'
    'a=ice-ufrag:\x07\r\na=ice-pwd:\x08\r\n'
    'a=ice-options:trickle renomination\r\n'
    'a=fingerprint:sha-256 #\r\na=setup:active\r\na=setup:actpass\r\n'
    'a=mid:0\r\na=sctp-port:5000\r\na=max-message-size:262144\r\n',
  ),
);

/// zlib's own first bytes (settings and dictionary id): always the same.
final _packedHeader = _packedZlib.encode(const []).sublist(0, 6);

/// The values in an SDP that are random, so zlib can't shrink them as text:
/// ICE name and password, addresses, long numbers.
final _sdpValue = RegExp(
  r'(?<=^a=ice-(?:ufrag|pwd):)[A-Za-z0-9+/]+(?=\r?$)'
  r'|(?<= )[0-9a-f]{0,4}(?::[0-9a-f]{0,4}){2,7}(?= )'
  r'|(?<![\d.])\d{1,3}(?:\.\d{1,3}){3}(?![\d.])'
  r'|(?<![\d.])[1-9]\d{3,17}(?![\d.])|(?<=^o=- )[1-9]\d{18}(?= )',
  multiLine: true,
);

/// Values the dictionary has: shorter left as text.
final _knownValue = RegExp(
  r'^(?:127\.0\.0\.1|0\.0\.0\.0|5000|262144|21220[0-9]{5}|2122[12][0-9]{5}'
  r'|1518[0-9]{6})$',
);

/// [value] as a marker (control characters never occur in an SDP) and bytes.
(String, List<int>)? _packValue(String value, List<int>? lastIPv6) {
  if (_knownValue.hasMatch(value)) return null;
  final address = InternetAddress.tryParse(value);
  if (address != null) {
    final raw = address.rawAddress;
    if (raw.length == 4) return ('\x04', raw);
    // Two addresses of one network share their first half.
    final near =
        lastIPv6 != null &&
        [for (var i = 0; i < 8; i++) raw[i] == lastIPv6[i]].every((s) => s);
    return near ? ('\x06', raw.sublist(8)) : ('\x05', raw);
  }
  final number = int.tryParse(value);
  if (number != null) {
    final (marker, size) = number < 1 << 16
        ? ('\x01', 2)
        : number < 1 << 32
        ? ('\x02', 4)
        : ('\x03', 8);
    return (
      marker,
      [for (var i = size - 1; i >= 0; i--) number >> (8 * i) & 0xff],
    );
  }
  return switch (value.length) {
    4 => ('\x07', base64Decode(value)),
    24 => ('\x08', base64Decode(value)),
    _ => null,
  };
}

Uint8List _packSdp(String sdp) {
  final values = BytesBuilder();
  List<int>? lastIPv6;
  final text = sdp.replaceAllMapped(_sdpValue, (match) {
    final packed = _packValue(match[0]!, lastIPv6);
    if (packed == null) return match[0]!;
    values.add(packed.$2);
    if (packed.$1 == '\x05') lastIPv6 = packed.$2;
    return packed.$1;
  });
  final zipped = _packedZlib.encode(utf8.encode(text)).sublist(6);
  return (BytesBuilder()
        ..addByte(zipped.length >> 8)
        ..addByte(zipped.length & 0xff)
        ..add(zipped)
        ..add(values.takeBytes()))
      .takeBytes();
}

String _unpackSdp(Uint8List packed) {
  final end = 2 + (packed[0] << 8 | packed[1]);
  final text = _packedZlib.decode([
    ..._packedHeader,
    ...packed.sublist(2, end),
  ]);
  if (text.length > 32 * 1024) throw const FormatException('SDP size');
  var at = end;
  List<int> take(int n) => packed.sublist(at, at += n);
  List<int>? lastIPv6;
  String address(List<int> raw) =>
      InternetAddress.fromRawAddress(Uint8List.fromList(raw)).address;
  String number(int n) => '${take(n).fold<int>(0, (v, b) => v << 8 | b)}';
  final sdp = utf8.decode(text).replaceAllMapped(RegExp('[\x01-\x08]'), (m) {
    return switch (m[0]!.codeUnitAt(0)) {
      1 => number(2),
      2 => number(4),
      3 => number(8),
      4 => address(take(4)),
      5 => address(lastIPv6 = take(16)),
      6 => address([...lastIPv6!.take(8), ...take(8)]),
      7 => base64Encode(take(3)),
      _ => base64Encode(take(18)),
    };
  });
  if (at != packed.length) throw const FormatException('SDP values');
  return sdp;
}

/// [_packSdp] if [_unpackSdp] gives exactly the same text back, else null.
Uint8List? _packedExactly(String sdp) {
  try {
    final packed = _packSdp(sdp);
    return _unpackSdp(packed) == sdp ? packed : null;
  } catch (_) {
    return null; // An SDP written in some other way: zlib it as it is.
  }
}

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
  final rest = sdp.replaceFirst(hash, '#');
  final packed = w.compact ? _packedExactly(rest) : null;
  // No length means: as in version 3.
  if (w.compact) w.bytes(packed ?? const []);
  if (packed == null) w.bytes(_sdpZlib.encode(utf8.encode(rest)));
}

String _readSdp(_Reader r) {
  final hash = [
    for (final b in r._take(32)) b.toRadixString(16).padLeft(2, '0'),
  ].join(':').toUpperCase();
  final packed = r.compact ? r.bytes() : Uint8List(0);
  final String text;
  if (packed.isNotEmpty) {
    text = _unpackSdp(packed);
  } else {
    final raw = _sdpZlib.decode(r.bytes());
    if (raw.length > 32 * 1024) throw const FormatException('SDP size');
    text = utf8.decode(raw);
  }
  final sdp = text.replaceFirst('a=fingerprint:sha-256 #', 'a=fingerprint:sha-256 $hash');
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
    this.compact = true,
  });

  /// False for a version 3 code, which an older build can read too.
  final bool compact;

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
    final w = _Writer(compact: compact)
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
    return w.link('join');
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
          compact: r.compact,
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
    this.compact = true,
  });

  /// See [ConnectDirectInvite.compact].
  final bool compact;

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
    final w = _Writer(compact: compact)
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
    return w.link('reply');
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
