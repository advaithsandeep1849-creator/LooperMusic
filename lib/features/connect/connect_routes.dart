import 'dart:io';

import 'connect_direct_codes.dart';

/// Which addresses a phone has, for telling the user whether an internet
/// link can work. Without a server in between, only these can carry one.
class ConnectAddresses {
  ConnectAddresses(Iterable<InternetAddress> all)
    : ipv6 = all.where(isGlobalIPv6).toList(),
      publicIPv4 = all.where(_isPublicIPv4).toList(),
      sharedIPv4 = all
          .where(
            (a) => a.type == InternetAddressType.IPv4 && !_isPublicIPv4(a),
          )
          .toList();

  factory ConnectAddresses.ofSdp(String sdp) =>
      ConnectAddresses(udpHostCandidates(sdp).map((c) => c.address));

  static Future<ConnectAddresses> ofThisPhone() async => ConnectAddresses([
    for (final interface in await NetworkInterface.list())
      ...interface.addresses,
  ]);

  /// Reachable from the internet unless the network blocks incoming calls;
  /// two phones that both have one can call each other at once.
  final List<InternetAddress> ipv6;
  final List<InternetAddress> publicIPv4;

  /// Behind a router or the carrier's shared address: can call out, but
  /// nobody can call in without knowing a public address for it.
  final List<InternetAddress> sharedIPv4;

  bool get hasIPv4 => publicIPv4.isNotEmpty || sharedIPv4.isNotEmpty;

  /// Whether any pair of addresses can link this phone with [other].
  bool canReach(ConnectAddresses other) =>
      (ipv6.isNotEmpty && other.ipv6.isNotEmpty) ||
      (publicIPv4.isNotEmpty && other.hasIPv4) ||
      (other.publicIPv4.isNotEmpty && hasIPv4) ||
      sharedIPv4.any((a) => other.sharedIPv4.any((b) => _sameNetwork(a, b)));

  /// For the log: kinds only, never the addresses.
  @override
  String toString() =>
      'IPv6: ${ipv6.isEmpty ? 'none' : 'yes'}, IPv4: '
      '${publicIPv4.isNotEmpty
          ? 'public'
          : sharedIPv4.isNotEmpty
          ? 'shared'
          : 'none'}';

  // ponytail: a /24, the size of nearly every home network and hotspot.
  static bool _sameNetwork(InternetAddress a, InternetAddress b) {
    final (x, y) = (a.rawAddress, b.rawAddress);
    // 192.0.0.x is Android's stand-in on IPv6-only mobile data; every such
    // phone has the same one.
    if (x[0] == 192 && x[1] == 0) return false;
    return x[0] == y[0] && x[1] == y[1] && x[2] == y[2];
  }

  static bool _isPublicIPv4(InternetAddress address) {
    if (address.type != InternetAddressType.IPv4) return false;
    final [a, b, c, _] = address.rawAddress;
    return !(a == 0 ||
        a == 10 ||
        a == 127 ||
        a >= 224 ||
        (a == 100 && b >= 64 && b < 128) || // carrier-shared
        (a == 169 && b == 254) ||
        (a == 172 && b >= 16 && b < 32) ||
        (a == 192 && b == 168) ||
        (a == 192 && b == 0 && c == 0));
  }
}

String _network64(InternetAddress a) => a.rawAddress.take(8).join('.');

/// Leaves out the addresses of [sdp] that only make the code longer: TCP,
/// repeats, a second IPv6 of the same network, and link-local or private IPv6
/// (IPv4 covers the local network). Lines that stay are WebRTC's own text.
String slimSdp(String sdp) {
  final seen = <String>{};
  final kept = <String>[];
  final spare = <String>[];
  for (final line in sdp.split('\r\n')) {
    if (!line.startsWith('a=candidate:')) {
      kept.add(line);
      continue;
    }
    final address = udpHostCandidates(line).firstOrNull?.address;
    if (address == null) continue;
    final v4 = address.type == InternetAddressType.IPv4;
    if (!seen.add(v4 ? address.address : _network64(address))) continue;
    (v4 || isGlobalIPv6(address) ? kept : spare).add(line);
  }
  final slim = kept.join('\r\n');
  if (spare.isEmpty || udpHostCandidates(slim).isNotEmpty) return slim;
  // Nothing better to offer: keep the first, where candidates go.
  final at = kept.indexWhere((l) => l.startsWith('c=')) + 1;
  return (kept..insert(at, spare.first)).join('\r\n');
}

/// [endpoints] without second IPv6 addresses of a network that [sdp] already
/// has one of: that one costs 3 bytes in the code, another one 19.
List<String> slimEndpoints(List<String> endpoints, String sdp) {
  final known = [
    for (final c in udpHostCandidates(sdp))
      if (isGlobalIPv6(c.address)) c.address,
  ];
  return endpoints.where((endpoint) {
    final address = InternetAddress.tryParse(parseEndpoint(endpoint)!.host);
    if (address == null || !isGlobalIPv6(address)) return true;
    final same = known.where((k) => _network64(k) == _network64(address));
    return same.isEmpty || same.contains(address);
  }).toList();
}
