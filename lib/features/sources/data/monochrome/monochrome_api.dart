import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:http/http.dart' as http;
import 'package:looper_player/features/sources/data/flac_probe.dart';
import 'package:looper_player/features/sources/domain/stream_format.dart';

class MonochromeTrack {
  const MonochromeTrack({
    required this.id,
    required this.title,
    required this.artist,
    this.album,
    this.durationMs,
    this.artUrl,
    this.isrc,
  });

  final String id;
  final String title;
  final String artist;
  final String? album;
  final int? durationMs;
  final String? artUrl;
  final String? isrc;

  int? get durationSec =>
      durationMs == null ? null : (durationMs! / 1000).round();
}

class _CachedProbe {
  _CachedProbe(this.result, this.at);
  final ProbeResult result;
  final DateTime at;
}

/// HTTP client for Monochrome's public track search and FLAC stream endpoints
/// (`docs/lossless/20`). Adapted from Echo Music (GPL-3.0) `ExtraAudioSources.kt`,
/// hardened with real `durationMs`, `artistNames` parsing, and 429 cooldown.
class MonochromeApi {
  MonochromeApi({http.Client? client, String baseUrl = _defaultBase})
    : _client = client ?? http.Client(),
      _baseUrl = baseUrl.replaceAll(RegExp(r'/+$'), '');

  final http.Client _client;
  final String _baseUrl;

  static const _defaultBase = 'https://tracks.monochrome.st';
  static const _timeout = Duration(seconds: 6);
  static const _probeBodyTimeout = Duration(milliseconds: 250);
  static const _probeTtl = Duration(minutes: 10);
  static const _rateLimitCooldown = Duration(minutes: 2);
  // A 401 came back for the same songs on every play (27 in one log), and
  // several songs in a row means the service is refusing us altogether.
  static const _refusedTtl = Duration(minutes: 30);
  static const _refusalsBeforeQuiet = 3;

  static const userAgent =
      'Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 '
      '(KHTML, like Gecko) Chrome/134.0.0.0 Safari/537.36';

  static const headers = {
    'Accept': 'application/json',
    'User-Agent': userAgent,
  };

  DateTime? _quietUntil;
  int _refusals = 0;
  final _probeCache = <String, _CachedProbe>{};

  bool get isRateLimited =>
      _quietUntil != null && _quietUntil!.isAfter(DateTime.now());

  Uri searchUri(String query, {int limit = 10}) =>
      Uri.parse('$_baseUrl/search/tracks').replace(
        queryParameters: {
          'q': query,
          'limit': limit.clamp(1, 25).toString(),
        },
      );

  String streamUrl(String trackId) =>
      '$_baseUrl/track/${Uri.encodeComponent(trackId)}';

  Future<bool> ping() async {
    final res = await _client
        .get(searchUri('test', limit: 1), headers: headers)
        .timeout(_timeout);
    if (res.statusCode == 429 || res.statusCode == 503) {
      _quietUntil = DateTime.now().add(_rateLimitCooldown);
    }
    return res.statusCode >= 200 && res.statusCode < 300;
  }

  Future<List<MonochromeTrack>> search(String query, {int limit = 10}) async {
    if (isRateLimited) {
      throw http.ClientException(
        'Monochrome cooling down',
        searchUri(query, limit: limit),
      );
    }
    final uri = searchUri(query, limit: limit);
    final res = await _client.get(uri, headers: headers).timeout(_timeout);
    if (res.statusCode == 429 || res.statusCode == 503) {
      _quietUntil = DateTime.now().add(_rateLimitCooldown);
      throw http.ClientException('Monochrome HTTP ${res.statusCode}', uri);
    }
    if (res.statusCode < 200 || res.statusCode >= 300) {
      throw http.ClientException('Monochrome HTTP ${res.statusCode}', uri);
    }
    final decoded = jsonDecode(utf8.decode(res.bodyBytes));
    if (decoded is! Map<String, dynamic>) {
      throw http.ClientException('Monochrome: unexpected response', uri);
    }
    final tracks = decoded['tracks'];
    if (tracks is! List) return const [];
    return [
      for (final item in tracks)
        if (item is Map<String, dynamic>) ?_parseTrack(item),
    ];
  }

  /// Probes `bytes=0-63` for [url]. Parses `fLaC` + `STREAMINFO` when bytes
  /// arrive within [_probeBodyTimeout]; on cold-cache proxy stalls where 206
  /// binary headers already arrived, returns unverified FLAC so `SourceResolver`'s
  /// 4s budget is not blown and `mpv` verifies on open.
  Future<ProbeResult> probeStream(String url, {http.Client? client}) async {
    final now = DateTime.now();
    final cached = _probeCache[url];
    if (cached != null &&
        now.difference(cached.at) <
            (cached.result.rejected ? _refusedTtl : _probeTtl)) {
      return cached.result;
    }
    const claimed = StreamFormat(codec: 'flac');
    final httpClient = client ?? _client;
    try {
      final req = http.Request('GET', Uri.parse(url))
        ..headers['User-Agent'] = userAgent
        ..headers['Range'] = 'bytes=0-63';
      final streamed = await httpClient.send(req).timeout(_timeout);
      if (streamed.statusCode == 429 || streamed.statusCode == 503) {
        _quietUntil = DateTime.now().add(_rateLimitCooldown);
      }
      if (streamed.statusCode >= 400) {
        await streamed.stream.drain<void>().catchError((_) {});
        final refused = ProbeResult(
          format: claimed,
          rejected: true,
          rejectReason: 'HTTP ${streamed.statusCode}',
        );
        if (streamed.statusCode == 401) {
          _probeCache[url] = _CachedProbe(refused, now);
          if (++_refusals >= _refusalsBeforeQuiet) {
            _refusals = 0;
            _quietUntil = now.add(_refusedTtl);
          }
        }
        return refused;
      }
      _refusals = 0;

      final seekable = streamed.statusCode == 206;
      int? totalBytes;
      final contentRange = streamed.headers['content-range'];
      if (contentRange != null) {
        final slash = contentRange.lastIndexOf('/');
        if (slash != -1) {
          totalBytes = int.tryParse(contentRange.substring(slash + 1).trim());
        }
      } else {
        totalBytes = int.tryParse(streamed.headers['content-length'] ?? '');
      }

      final builder = BytesBuilder(copy: false);
      try {
        await for (final chunk in streamed.stream.timeout(_probeBodyTimeout)) {
          builder.add(chunk);
          if (builder.length >= 64) break;
        }
      } on TimeoutException {
        if (builder.isEmpty &&
            _looksLikeAudioHeaders(
              streamed.statusCode,
              streamed.headers,
              totalBytes,
            )) {
          final fallback = ProbeResult(
            format: claimed.copyWith(verified: false),
            seekable: seekable,
          );
          _probeCache[url] = _CachedProbe(fallback, now);
          return fallback;
        }
        rethrow;
      }

      final result = probeBytes(
        builder.takeBytes(),
        claimed: claimed,
        totalBytes: totalBytes,
        seekable: seekable,
      );
      if (!result.rejected) {
        _probeCache[url] = _CachedProbe(result, now);
      }
      return result;
    } catch (e) {
      return ProbeResult(
        format: claimed,
        rejected: true,
        rejectReason: e.toString(),
      );
    }
  }

  static bool _looksLikeAudioHeaders(
    int statusCode,
    Map<String, String> headers,
    int? totalBytes,
  ) {
    if (statusCode != 200 && statusCode != 206) return false;
    if (totalBytes != null && totalBytes <= 64) return false;
    final ct = (headers['content-type'] ?? '').toLowerCase();
    if (ct.startsWith('text/') ||
        ct.contains('json') ||
        ct.contains('xml') ||
        ct.contains('html')) {
      return false;
    }
    return true;
  }

  static MonochromeTrack? _parseTrack(Map<String, dynamic> raw) {
    if (raw['playable'] == false) return null;
    final id = (raw['trackId'] ?? raw['id'])?.toString().trim() ?? '';
    final title = raw['title']?.toString().trim() ?? '';
    if (id.isEmpty || title.isEmpty) return null;

    final artist = _readArtists(raw);
    final albumRaw = (raw['album'] ?? raw['releaseName'])?.toString().trim();
    final album = (albumRaw == null || albumRaw.isEmpty) ? null : albumRaw;

    int? durationMs;
    final rawDur = raw['duration'];
    final numDur = rawDur is num
        ? rawDur.toDouble()
        : double.tryParse(rawDur?.toString() ?? '');
    if (numDur != null && numDur > 0) {
      // Monochrome returns duration in ms (e.g. 200040); treat small values as s.
      durationMs = numDur < 3600 ? (numDur * 1000).round() : numDur.round();
    }

    final artRaw = (raw['artwork'] ?? raw['artworkURL'])?.toString().trim();
    final artUrl = (artRaw != null && artRaw.startsWith('https://'))
        ? artRaw
        : null;

    final isrcRaw = raw['isrc']?.toString().trim();
    final isrc = (isrcRaw == null || isrcRaw.isEmpty) ? null : isrcRaw;

    return MonochromeTrack(
      id: id,
      title: title,
      artist: artist,
      album: album,
      durationMs: durationMs,
      artUrl: artUrl,
      isrc: isrc,
    );
  }

  static String _readArtists(Map<String, dynamic> raw) {
    final names = raw['artistNames'];
    if (names is List) {
      final joined = names
          .map((e) => e?.toString().trim() ?? '')
          .where((e) => e.isNotEmpty)
          .join(', ');
      if (joined.isNotEmpty) return joined;
    }
    final artists = raw['artists'];
    if (artists is List) {
      final joined = artists
          .map((e) {
            if (e is Map) return e['name']?.toString().trim() ?? '';
            return e?.toString().trim() ?? '';
          })
          .where((e) => e.isNotEmpty)
          .join(', ');
      if (joined.isNotEmpty) return joined;
    }
    return raw['artist']?.toString().trim() ?? '';
  }
}
