import 'dart:ffi';
import 'dart:convert';
import 'dart:io';

import 'package:isar_community/isar.dart';
import 'package:looper_player/features/library/domain/models/models.dart';

/// Export display fields only. Run against a copy so migrations and locks
/// never touch the user's library.
Future<void> main(List<String> args) async {
  final [support, preferences, library, output] = args;
  final temp = await Directory.systemTemp.createTemp('looper-snapshot-');
  try {
    await File('$support/default.isar').copy('${temp.path}/default.isar');
    await Isar.initializeIsarCore(libraries: {Abi.current(): library});
    final db = await Isar.open([
      SongSchema,
      AlbumSchema,
      ArtistSchema,
      PlaylistSchema,
      AppSettingsSchema,
      PlayEventSchema,
      TrustedDeviceSchema,
    ], directory: temp.path);
    dynamic pref(String key) {
      final file = File('$preferences/${key}_v1.json');
      return file.existsSync() ? jsonDecode(file.readAsStringSync()) : null;
    }

    final identity = pref('connect_identity');
    final profiles = pref('connect_peer_profiles');
    final peers = await db.trustedDevices.where().findAll();
    await File(output).writeAsString(
      jsonEncode({
        'device': identity['name'],
        'platform': identity['platform'],
        'enabled': pref('connect_enabled') == true,
        'cache': pref('connect_cache_songs') != false,
        'captured': DateTime.now().toIso8601String(),
        'peers': [
          for (final p in peers)
            {
              'name': profiles?[p.deviceId]?['name'] ?? p.deviceName,
              'model': p.deviceName,
              'platform': p.platform,
              'lastSeen': p.lastSeenAt.toLocal().toIso8601String(),
            },
        ],
      }),
    );
    await db.close();
  } finally {
    await temp.delete(recursive: true);
  }
}
