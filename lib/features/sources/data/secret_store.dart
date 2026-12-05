import 'dart:io';

import 'package:flutter/services.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';

/// Sealed secret storage for source credentials (addon token paths, Subsonic
/// passwords/API keys, Jellyfin tokens), outside `LocalJsonStore` so secrets
/// never land in backups (`docs/lossless/10`).
abstract final class SecretStore {
  static const _channel = MethodChannel('com.looper.music/secret_box');

  static Future<File> _file(String ref) async {
    final safeRef = ref.replaceAll(RegExp(r'[^a-zA-Z0-9_-]'), '_');
    final dir = await getApplicationSupportDirectory();
    final box = Directory(p.join(dir.path, 'source_secrets'));
    if (!await box.exists()) await box.create(recursive: true);
    return File(p.join(box.path, safeRef));
  }

  static Future<void> save(String ref, String secret) async {
    final file = await _file(ref);
    if (Platform.isAndroid) {
      final sealed = await _channel.invokeMethod<String>('seal', {
        'text': secret,
      });
      await file.writeAsString(sealed!, flush: true);
      return;
    }
    if (!await file.exists()) await file.create(recursive: true);
    if (!Platform.isWindows) {
      await Process.run('chmod', ['600', file.path]);
    }
    await file.writeAsString(secret, flush: true);
  }

  static Future<String?> load(String ref) async {
    try {
      final file = await _file(ref);
      if (!await file.exists()) return null;
      final text = await file.readAsString();
      if (Platform.isAndroid) {
        return await _channel.invokeMethod<String>('open', {'text': text});
      }
      return text;
    } catch (_) {
      return null;
    }
  }

  static Future<void> delete(String ref) async {
    try {
      final file = await _file(ref);
      if (await file.exists()) await file.delete();
    } catch (_) {}
  }
}
