import 'package:flutter/foundation.dart';
import 'package:looper_player/core/services/storage/db_service.dart';
import 'package:looper_player/core/services/storage/local_json_store.dart';

import 'connect_playback_protocol.dart';

/// The songs played together with each paired device ("Both"), for the chips
/// in History. This phone writes down what it played itself; nothing is asked
/// from or sent to the other device.
class ConnectHistory extends ChangeNotifier {
  static const _storageKey = 'connect_device_history_v1';
  static const maxSongs = 200;

  final Map<String, List<ConnectTrackDescriptor>> _songs = {};
  Future<void>? _loading;
  String? _lastPlayed;

  Future<void> load() => _loading ??= () async {
    final stored = await LocalJsonStore.read(_storageKey);
    if (stored is! Map) return;
    for (final MapEntry(:key, :value) in stored.entries) {
      if (key is String) _songs[key] = _read(value);
    }
  }();

  /// Newest first.
  List<ConnectTrackDescriptor> songsOf(String deviceId) =>
      _songs[deviceId] ?? const [];

  /// [song] is playing here and on [deviceIds]. Called with every position
  /// tick, so the same song on the same devices returns at once.
  Future<void> played(Song song, Set<String> deviceIds) async {
    final now = '${song.path}|${(deviceIds.toList()..sort()).join('|')}';
    if (now == _lastPlayed) return;
    _lastPlayed = now;
    if (deviceIds.isEmpty) return;
    final track = ConnectTrackDescriptor.fromSong(song);
    await load();
    for (final id in deviceIds) {
      final songs = _songs[id] ??= [];
      songs
        ..removeWhere((t) => t.trackKey == track.trackKey)
        ..insert(0, track);
      if (songs.length > maxSongs) songs.removeLast();
    }
    notifyListeners();
    await _save();
  }

  Future<void> forget(String deviceId) async {
    await load();
    if (_songs.remove(deviceId) != null) await _save();
    notifyListeners();
  }

  static List<ConnectTrackDescriptor> _read(Object? value) {
    final songs = <ConnectTrackDescriptor>[];
    if (value is! List) return songs;
    for (final entry in value) {
      try {
        songs.add(ConnectTrackDescriptor.fromJson(entry));
      } on FormatException {
        // One bad entry doesn't cost the rest.
      }
    }
    return songs;
  }

  Future<void> _save() => LocalJsonStore.write(_storageKey, {
    for (final MapEntry(:key, :value) in _songs.entries)
      key: [for (final track in value) track.toJson()],
  });
}
