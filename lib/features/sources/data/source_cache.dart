import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;

import 'package:crypto/crypto.dart';
import 'package:flutter/foundation.dart';
import 'package:http/http.dart' as http;
import 'package:looper_player/core/utils/logger_helper.dart';
import 'package:looper_player/features/sources/domain/music_source.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';

/// Whole-song audio cache for user-added sources and substituted YouTube tracks.
///
/// Separate from `OnlineCache` (`online_audio/`) so large FLACs do not evict
/// YouTube Opus files, and so a YouTube cache entry is never spliced with a
/// different source's container (`docs/lossless/08`).
class SourceCache {
  SourceCache._();
  static final instance = SourceCache._();

  static const _chunk = 2 * 1024 * 1024;
  static const _exts = [
    'flac',
    'm4a',
    'wav',
    'aiff',
    'mp3',
    'ogg',
    'opus',
    'aac',
  ];
  static const _tag = 'SourceCache';

  Future<Directory>? _dir;
  final _downloads = <String, Future<String?>>{};
  Directory? _overrideDir;

  /// Default cache limit in MB (2048 MB = 2 GB).
  int limitMB = 2048;

  Future<Directory> _directory() => _dir ??= _init();

  @visibleForTesting
  static void resetForTesting({Directory? directory}) {
    instance._dir = null;
    instance._overrideDir = directory;
    instance._downloads.clear();
  }

  /// Filesystem-safe cache key for `(songPath, tier)`.
  static String keyFor(String songPath, String tier) {
    final digest = sha1.convert(utf8.encode('$songPath|$tier'));
    return digest.toString();
  }

  Future<Directory> _init() async {
    final dir =
        _overrideDir ??
        Directory(
          p.join((await getApplicationCacheDirectory()).path, 'source_audio'),
        );
    await dir.create(recursive: true);
    try {
      if (await dir.exists()) {
        await for (final f in dir.list()) {
          if (f.path.endsWith('.partial')) {
            try {
              await f.delete();
            } catch (_) {}
          }
        }
      }
    } catch (_) {}
    return dir;
  }

  /// Returns the cached file path for [songPath] at [tier], or null.
  /// If [allowLowerTier] is true (offline fallback), checks `high` and `low`
  /// when `lossless` is missing.
  Future<String?> cachedPath(
    String songPath,
    String tier, {
    bool allowLowerTier = false,
  }) async {
    final dir = await _directory();
    final tiers = allowLowerTier && tier == 'lossless'
        ? const ['lossless', 'high', 'low']
        : [tier];

    for (final t in tiers) {
      final key = keyFor(songPath, t);
      for (final ext in _exts) {
        final f = File(p.join(dir.path, '$key.$ext'));
        if (await f.exists()) {
          try {
            await f.setLastModified(DateTime.now());
          } catch (_) {}
          return f.path;
        }
      }
    }
    return null;
  }

  bool isDownloading(String songPath, String tier) =>
      _downloads.containsKey(keyFor(songPath, tier));

  /// Downloads [stream] into the source cache under `(songPath, tier)`.
  /// Single-flight per `(songPath, tier)`. Never logs [stream.url].
  Future<String?> download(
    String songPath,
    String tier,
    SourceStream stream, {
    http.Client? client,
    void Function(double progress)? onProgress,
  }) {
    final key = keyFor(songPath, tier);
    return _downloads[key] ??=
        _download(
          key,
          songPath,
          tier,
          stream,
          client: client,
          onProgress: onProgress,
        ).whenComplete(() {
          _downloads.remove(key);
        });
  }

  static String _extensionFor(SourceStream stream) {
    final c = stream.format.codec?.toLowerCase();
    if (c == 'alac' || c == 'aac') return 'm4a';
    if (c == 'vorbis') return 'ogg';
    if (c != null && _exts.contains(c)) return c;
    final path = Uri.tryParse(stream.url)?.path.toLowerCase() ?? '';
    for (final ext in _exts) {
      if (path.endsWith('.$ext')) return ext;
    }
    return 'flac';
  }

  Future<String?> _download(
    String key,
    String songPath,
    String tier,
    SourceStream stream, {
    http.Client? client,
    void Function(double progress)? onProgress,
  }) async {
    if (stream.transport != StreamTransport.progressive) return null;
    final existing = await cachedPath(songPath, tier);
    if (existing != null) return existing;

    final dir = await _directory();
    final partial = File(p.join(dir.path, '$key.partial'));
    final ownedClient = client == null;
    final httpClient = client ?? http.Client();
    IOSink? sink;
    try {
      sink = partial.openWrite();
      var pos = 0;
      int? total;
      while (total == null || pos < total) {
        final end = total == null
            ? pos + _chunk - 1
            : math.min(pos + _chunk, total) - 1;
        final req = http.Request('GET', Uri.parse(stream.url));
        req.headers.addAll(stream.headers);
        if (stream.userAgent != null) {
          req.headers['User-Agent'] = stream.userAgent!;
        }
        if (stream.seekable) {
          req.headers['Range'] = 'bytes=$pos-$end';
        }
        final res = await httpClient
            .send(req)
            .timeout(const Duration(seconds: 30));
        if (res.statusCode != 206 && res.statusCode != 200) {
          await res.stream.drain<void>();
          throw HttpException('HTTP ${res.statusCode}');
        }
        if (res.statusCode == 200 && pos > 0) {
          await res.stream.drain<void>();
          throw const HttpException('server ignored the byte range');
        }
        final cr = res.headers['content-range'];
        if (cr != null) {
          total ??= int.tryParse(cr.split('/').last.trim());
        } else if (res.statusCode == 200) {
          total ??= int.tryParse(res.headers['content-length'] ?? '');
        }

        var got = 0;
        await for (final bytes in res.stream.timeout(
          const Duration(seconds: 30),
        )) {
          sink.add(bytes);
          got += bytes.length;
        }
        if (got == 0) break;
        pos += got;
        if (total != null && total > 0) {
          onProgress?.call((pos / total).clamp(0.0, 1.0));
        }
        if (res.statusCode == 200 || total == null) break;
      }
      await sink.close();
      sink = null;
      if (total != null && pos < total) {
        throw HttpException('incomplete: $pos of $total');
      }
      final ext = _extensionFor(stream);
      final done = await partial.rename(p.join(dir.path, '$key.$ext'));
      unawaited(evict());
      return done.path;
    } catch (e) {
      LoggerHelper.write('$_tag: download of $songPath failed', e);
      await sink?.close();
      try {
        await partial.delete();
      } catch (_) {}
      return null;
    } finally {
      if (ownedClient) httpClient.close();
    }
  }

  Future<int> sizeBytes() async {
    var total = 0;
    final dir = await _directory();
    await for (final f in dir.list()) {
      if (f is File && !f.path.endsWith('.partial')) {
        total += await f.length();
      }
    }
    return total;
  }

  Future<void> clear() async {
    final dir = await _directory();
    await for (final f in dir.list()) {
      final name = p.basename(f.path);
      if (_downloads.keys.any((k) => name.startsWith(k))) continue;
      try {
        await f.delete();
      } catch (_) {}
    }
  }

  Future<void> evict() async {
    final limit = limitMB * 1024 * 1024;
    final dir = await _directory();
    final files = <(File, int, DateTime)>[];
    var total = 0;
    await for (final f in dir.list()) {
      if (f is! File || f.path.endsWith('.partial')) continue;
      final stat = await f.stat();
      files.add((f, stat.size, stat.modified));
      total += stat.size;
    }
    if (total <= limit) return;
    files.sort((a, b) => a.$3.compareTo(b.$3));
    for (final (f, size, _) in files) {
      if (total <= limit) break;
      try {
        await f.delete();
        total -= size;
      } catch (_) {}
    }
  }
}
