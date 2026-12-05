import 'dart:async';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:http/http.dart' as http;
import 'package:looper_player/core/services/storage/local_json_store.dart';
import 'package:looper_player/core/utils/logger_helper.dart';
import 'package:looper_player/features/artwork/domain/animated_artwork_models.dart';
import 'package:looper_player/features/library/domain/models/models.dart';
import 'package:looper_player/features/online/data/online_api.dart';
import 'package:looper_player/features/online/data/innertube.dart';
import 'package:looper_player/features/online/data/online_settings.dart';
import 'package:looper_player/features/online/data/stream_resolver.dart';

/// A YouTube video shown as moving artwork, by its stream URL.
class YoutubeArtworkVideo {
  const YoutubeArtworkVideo({
    required this.videoId,
    required this.userAgent,
    required this.synced,
  });

  final String videoId;
  final String userAgent;

  /// The video runs as long as the song (within 2.5 s): it follows the
  /// song's position. Otherwise it loops on its own as a backdrop.
  final bool synced;
}

/// The song's own YouTube Music video as moving artwork (online songs).
///
/// A song row is an audio track whose "video" is its still cover, so its
/// music video is found through the Song / Video toggle; official videos
/// play as they are; fan uploads (lyric videos, edits) are skipped.
abstract final class YoutubeVideoArtwork {
  static const _tag = 'YoutubeVideoArtwork';
  static const _counterpartKey = 'yt_video_counterpart_v1';

  static final _byUrl = <String, YoutubeArtworkVideo>{};
  static final _resolved = <String, (AnimatedArtwork, DateTime)>{};
  static final _none = <String>{};
  static final _inFlight = <String, Future<AnimatedArtwork?>>{};
  static Map<String, dynamic>? _counterparts;

  /// How to play [url] when it is one of these videos, else null.
  static YoutubeArtworkVideo? infoFor(String url) => _byUrl[url];

  /// The video for [song] as an [AnimatedArtwork] (its URL in every slot),
  /// or null: not online, no video, or YouTube is holding us back.
  static Future<AnimatedArtwork?> resolve(Song song) {
    final id = song.videoId;
    if (id == null || _none.contains(id)) return Future.value();
    final hit = _resolved[id];
    if (hit != null && DateTime.now().isBefore(hit.$2)) {
      return Future.value(hit.$1);
    }
    return _inFlight[id] ??=
        _resolve(
          id,
          song.duration,
          // A block, not `=> remove(id)`: remove returns this very future and
          // whenComplete would wait on it forever.
        ).whenComplete(() {
          _inFlight.remove(id);
        });
  }

  static Future<AnimatedArtwork?> _resolve(String id, int? songMs) async {
    try {
      final maxHeight = await isNetworkMetered() ? 480 : 720;
      final resolver = StreamResolver.instance;
      var pick = await resolver.resolveVideo(id, maxHeight: maxHeight);
      if (pick == null) return null; // Held back or failed: try again later.
      if (pick.musicVideoType == 'MUSIC_VIDEO_TYPE_UGC') {
        _none.add(id);
        return null;
      }
      if (pick.isStillCover) {
        final videoId = await _counterpart(id);
        if (videoId == null) {
          _none.add(id);
          return null;
        }
        pick = await resolver.resolveVideo(videoId, maxHeight: maxHeight);
        if (pick == null || pick.isStillCover) return null;
      }

      final video = pick.durationMs;
      _byUrl[pick.url] = YoutubeArtworkVideo(
        videoId: id,
        userAgent: pick.userAgent,
        synced:
            video != null &&
            songMs != null &&
            songMs > 0 &&
            (video - songMs).abs() <= 2500,
      );
      final art = AnimatedArtwork(
        key: 'ytv:$id',
        urlSquare: pick.url,
        urlTall: pick.url,
        urlWide: pick.url,
        fetchedAt: DateTime.now().millisecondsSinceEpoch,
        hasMotion: true,
      );
      _resolved[id] = (art, pick.expires);
      while (_resolved.length > 32) {
        _byUrl.remove(_resolved.remove(_resolved.keys.first)?.$1.urlSquare);
      }
      return art;
    } catch (e) {
      LoggerHelper.write('$_tag: $id failed', e);
      return null;
    }
  }

  /// The music video of song [id], remembered on disk: a song's video
  /// rarely changes, and each lookup is a request YouTube counts.
  static Future<String?> _counterpart(String id) async {
    final map = _counterparts ??= Map<String, dynamic>.from(
      (await LocalJsonStore.read(_counterpartKey)) as Map? ?? const {},
    );
    final known = map[id];
    if (known is Map && known['at'] is int) {
      final at = DateTime.fromMillisecondsSinceEpoch(known['at'] as int);
      if (DateTime.now().difference(at) < const Duration(days: 30)) {
        final v = known['v'] as String?;
        return v == null || v.isEmpty ? null : v;
      }
    }
    final found = await OnlineApi.videoCounterpart(id);
    map.remove(id);
    map[id] = {'v': found ?? '', 'at': DateTime.now().millisecondsSinceEpoch};
    while (map.length > 500) {
      map.remove(map.keys.first);
    }
    await LocalJsonStore.write(_counterpartKey, map);
    return found;
  }
}

/// googlevideo answers 403 to open-ended byte ranges ("bytes=0-", what the
/// Android video player asks for) and to whole-file requests, but serves
/// bounded ones. The player streams from this loopback server instead, which
/// turns each request into bounded 2 MB range requests, like the audio cache.
abstract final class YoutubeVideoProxy {
  static const _tag = 'YoutubeVideoProxy';
  static const _chunk = 2 * 1024 * 1024;
  static Future<HttpServer>? _server;
  static final _targets = <String, ({String url, String userAgent})>{};

  /// A loopback URL that plays [url] (sent with [userAgent]).
  static Future<String> urlFor(String url, String userAgent) async {
    final server = await (_server ??= _start());
    final key = '${url.hashCode.toUnsigned(32)}';
    _targets[key] = (url: url, userAgent: userAgent);
    while (_targets.length > 16) {
      _targets.remove(_targets.keys.first);
    }
    return 'http://127.0.0.1:${server.port}/v/$key.mp4';
  }

  static Future<HttpServer> _start() async {
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    server.listen((req) => unawaited(_serve(req)));
    return server;
  }

  static Future<void> _serve(HttpRequest req) async {
    final res = req.response;
    final name = req.uri.pathSegments.isEmpty ? '' : req.uri.pathSegments.last;
    final target = _targets[name.replaceAll('.mp4', '')];
    final total = target == null
        ? null
        : int.tryParse(Uri.parse(target.url).queryParameters['clen'] ?? '');
    if (target == null || total == null || total <= 0) {
      res.statusCode = HttpStatus.notFound;
      await res.close();
      return;
    }
    final range = parseRange(req.headers.value(HttpHeaders.rangeHeader), total);
    if (range == null) {
      res
        ..statusCode = HttpStatus.requestedRangeNotSatisfiable
        ..headers.set(HttpHeaders.contentRangeHeader, 'bytes */$total');
      await res.close();
      return;
    }
    final (start, end) = range;
    res
      ..statusCode = req.headers.value(HttpHeaders.rangeHeader) == null
          ? HttpStatus.ok
          : HttpStatus.partialContent
      ..headers.contentType = ContentType('video', 'mp4')
      ..headers.set(HttpHeaders.acceptRangesHeader, 'bytes')
      ..headers.contentLength = end - start + 1;
    if (res.statusCode == HttpStatus.partialContent) {
      res.headers.set(
        HttpHeaders.contentRangeHeader,
        'bytes $start-$end/$total',
      );
    }
    if (req.method == 'HEAD') {
      await res.close();
      return;
    }
    try {
      for (var pos = start; pos <= end; pos += _chunk) {
        final last = pos + _chunk - 1 < end ? pos + _chunk - 1 : end;
        final up = await InnerTube.instance.client.send(
          http.Request('GET', Uri.parse(target.url))
            ..headers['User-Agent'] = target.userAgent
            ..headers['Range'] = 'bytes=$pos-$last',
        );
        if (up.statusCode != HttpStatus.partialContent) {
          LoggerHelper.write('$_tag: googlevideo answered ${up.statusCode}');
          await up.stream.drain<void>();
          break;
        }
        await res.addStream(up.stream);
      }
    } catch (_) {
      // The player closed the connection (seek, dispose): nothing to do.
    }
    try {
      await res.close();
    } catch (_) {}
  }

  /// The inclusive byte span a Range header asks for, clamped to [total];
  /// no header means the whole file; null when it can't be served.
  @visibleForTesting
  static (int, int)? parseRange(String? header, int total) {
    if (header == null) return (0, total - 1);
    final m = RegExp(r'^bytes=(\d*)-(\d*)$').firstMatch(header.trim());
    if (m == null) return null;
    final a = m.group(1)!, b = m.group(2)!;
    if (a.isEmpty) {
      // Suffix range: the last N bytes.
      final n = int.tryParse(b);
      if (n == null || n <= 0) return null;
      return (total - n < 0 ? 0 : total - n, total - 1);
    }
    final start = int.parse(a);
    final end = b.isEmpty ? total - 1 : int.parse(b);
    if (start >= total || end < start) return null;
    return (start, end < total ? end : total - 1);
  }
}
