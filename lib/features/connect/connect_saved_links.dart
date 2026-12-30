import 'package:looper_player/core/services/storage/local_json_store.dart';

import 'connect_direct_codes.dart';

/// A phone linked by code or QR that Looper may link again by itself.
class ConnectSavedLink {
  ConnectSavedLink({required this.linkedAt, this.endpoints = const []});

  final DateTime linkedAt;

  /// Where that phone's listener was last reachable (`host:port`).
  List<String> endpoints;
}

/// Phones to link again after a restart, for as long as the user chose. Only
/// addresses and dates live here; keys stay with the paired device.
class ConnectSavedLinks {
  static const _key = 'connect_saved_links_v1';
  static const _daysKey = 'connect_remember_days_v1';
  /// 0 is always: until the device is unpaired.
  static const dayChoices = [1, 7, 28, 0];

  final Map<String, ConnectSavedLink> _links = {};
  int days = 0;
  bool _loaded = false;

  Future<void> load() async {
    if (_loaded) return;
    final storedDays = await LocalJsonStore.read(_daysKey);
    final stored = await LocalJsonStore.read(_key);
    if (_loaded) return;
    _loaded = true;
    if (dayChoices.contains(storedDays)) days = storedDays as int;
    if (stored is! Map) return;
    for (final MapEntry(:key, :value) in stored.entries) {
      if (key is! String || value is! Map || value['at'] is! int) continue;
      _links[key] = ConnectSavedLink(
        linkedAt: DateTime.fromMillisecondsSinceEpoch(value['at'] as int),
        endpoints: validEndpoints(value['e']),
      );
    }
  }

  /// At most six well-formed endpoints out of something another phone sent.
  static List<String> validEndpoints(Object? value) => value is List
      ? value
            .whereType<String>()
            .where((e) => parseEndpoint(e) != null)
            .take(6)
            .toList()
      : const [];

  Future<void> _save() => LocalJsonStore.write(_key, {
    for (final MapEntry(:key, :value) in _links.entries)
      key: {'at': value.linkedAt.millisecondsSinceEpoch, 'e': value.endpoints},
  });

  DateTime? expiryOf(String deviceId) =>
      _links[deviceId]?.linkedAt.add(Duration(days: days));

  bool isActive(String deviceId) => days == 0
      ? _links.containsKey(deviceId)
      : expiryOf(deviceId)?.isAfter(DateTime.now()) ?? false;

  /// Linked by the user a moment ago, so the other phone should save it too.
  bool isFresh(String deviceId) {
    final at = _links[deviceId]?.linkedAt;
    return at != null &&
        DateTime.now().difference(at) < const Duration(minutes: 2);
  }

  Iterable<String> get activeIds => _links.keys.where(isActive).toList();

  List<String> endpointsOf(String deviceId) =>
      _links[deviceId]?.endpoints ?? const [];

  Future<void> setDays(int value) async {
    days = value;
    await LocalJsonStore.write(_daysKey, value);
  }

  /// The time runs from the last code or QR, not from automatic relinks: a
  /// 24-hour link must not renew itself forever.
  Future<void> remember(String deviceId) async {
    await load();
    _links[deviceId] = ConnectSavedLink(
      linkedAt: DateTime.now(),
      endpoints: endpointsOf(deviceId),
    );
    await _save();
  }

  Future<void> setEndpoints(String deviceId, List<String> endpoints) async {
    final link = _links[deviceId];
    if (link == null || endpoints.isEmpty) return;
    link.endpoints = endpoints;
    await _save();
  }

  Future<void> forget(String deviceId) async {
    if (_links.remove(deviceId) != null) await _save();
  }
}
