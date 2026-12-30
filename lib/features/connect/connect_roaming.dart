import 'dart:async';
import 'dart:convert';

import 'connect_direct_codes.dart';

/// Keeps one open internet link alive when a phone changes network.
///
/// A new address goes to the other phone over the link itself, while the old
/// network still carries it: then both call each other, which most firewalls
/// allow. Once the link is silent, the last known addresses are called again.
/// See docs/connect-network-switch-plan.md.
class ConnectRoaming {
  ConnectRoaming({
    required this.send,
    required this.call,
    String remoteSdp = '',
    this.interval = const Duration(seconds: 4),
  }) {
    for (final line in remoteSdp.split(RegExp(r'\r?\n'))) {
      if (line.startsWith('a=')) _remember(line.substring(2));
    }
  }

  /// Older builds drop a '~' message with fewer than four '|' parts, so they
  /// ignore this one. It must never contain a '|' after the prefix.
  static const prefix = '~addr|';
  static const _maxAddresses = 12;

  final void Function(String message) send;

  /// Gives WebRTC an address of the other phone to call.
  final Future<void> Function(String candidate) call;
  final Duration interval;

  /// The other phone's addresses, oldest first.
  final List<String> _theirs = [];
  final Set<String> _sent = {};
  Timer? _calling;
  int _calls = 0;
  bool _closed = false;

  /// This phone has a new address.
  void found(String? candidate) {
    if (_closed || candidate == null || !_isUsable(candidate)) return;
    if (!_sent.add(candidate)) return;
    send('$prefix${jsonEncode(candidate)}');
  }

  /// Takes the other phone's new address. False when [message] is not one.
  bool receive(String message) {
    if (!message.startsWith(prefix)) return false;
    if (_closed) return true;
    try {
      final candidate = jsonDecode(message.substring(prefix.length));
      if (candidate is String && _remember(candidate)) _callOne(candidate);
    } on FormatException {
      // Damaged: the link goes on with the addresses it has.
    }
    return true;
  }

  /// The link went silent: calls every known address until [settled].
  void lost() {
    if (_closed || _calling != null) return;
    _callAll();
    _calling = Timer.periodic(interval, (_) => _callAll());
  }

  void settled() {
    _calling?.cancel();
    _calling = null;
  }

  void close() {
    _closed = true;
    settled();
  }

  void _callAll() => _theirs.toList().forEach(_callOne);

  /// WebRTC ignores a candidate it already had, so each call gets a new
  /// foundation. They start far above the ones used while linking.
  void _callOne(String candidate) {
    final rest = candidate.substring(candidate.indexOf(' '));
    unawaited(
      Future.sync(
        () => call('candidate:${1000000 + _calls++}$rest'),
      ).catchError((Object _) {}),
    );
  }

  bool _remember(String candidate) {
    if (!_isUsable(candidate)) return false;
    _theirs
      ..remove(candidate)
      ..add(candidate);
    if (_theirs.length > _maxAddresses) _theirs.removeAt(0);
    return true;
  }

  /// A UDP address of the phone itself that another phone could call.
  static bool _isUsable(String candidate) {
    if (candidate.length > 300 || candidate.contains(RegExp(r'[|\r\n]'))) {
      return false;
    }
    final found = udpHostCandidates('a=$candidate').firstOrNull;
    return found != null && !found.address.isLinkLocal;
  }
}
