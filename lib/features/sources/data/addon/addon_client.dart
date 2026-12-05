import 'dart:async';
import 'dart:convert';
import 'dart:math' as math;

import 'package:http/http.dart' as http;
import 'package:looper_player/core/utils/logger_helper.dart';
import 'package:looper_player/features/sources/data/addon/addon_models.dart';
import 'package:looper_player/features/sources/data/url_policy.dart';
import 'package:looper_player/features/sources/domain/music_source.dart';
import 'package:looper_player/features/sources/domain/source_config.dart';

class AddonException implements Exception {
  const AddonException(this.message);
  final String message;
  @override
  String toString() => message;
}

class BitChordOnlyException extends AddonException {
  const BitChordOnlyException() : super('Only works with the BitChord app');
}

class AddonRejectedException extends AddonException {
  const AddonRejectedException(super.message);
}

class AddonUnreachableException extends AddonException {
  const AddonUnreachableException(super.message);
}

class _Cached<T> {
  _Cached(this.value, this.at);
  final T value;
  final DateTime at;
}

/// HTTP client for BitChord-compatible addon servers (`docs/lossless/03`).
///
/// Never sends BitChord auth headers (`X-BitChord-*`) or BitChord's User-Agent.
class AddonClient {
  AddonClient({
    required this.baseUrl,
    this.sourceLabel = 'Addon',
    http.Client? client,
  }) : _client = client ?? http.Client();

  static const _maxManifestBytes = 256 * 1024;
  static const _maxSearchBytes = 2 * 1024 * 1024;
  static const _maxStreamBytes = 64 * 1024;
  static const _userAgent = 'LooperMusic/1.0';

  final String baseUrl;
  final String sourceLabel;
  final http.Client _client;

  final _inFlight = <String, Future<Object?>>{};
  _Cached<AddonPolicy>? _manifestCache;
  final _searchCache = <String, _Cached<List<AddonTrack>>>{};
  final _streamCache = <String, _Cached<AddonStreamAnswer>>{};
  DateTime? _quietUntil;

  /// Normalises user-pasted URLs (`https://host/`, `.../manifest.json`,
  /// `https://host/<token>/manifest.json`), keeping any token path segment.
  static String normalizeBase(String raw) {
    final t = raw.trim().replaceAll(RegExp(r'/+$'), '');
    if (t.isEmpty) return '';
    final slash = t.lastIndexOf('/');
    final last = slash == -1 ? t : t.substring(slash + 1);
    return t.contains('://') && last.toLowerCase().endsWith('.json')
        ? t.substring(0, t.length - last.length).replaceAll(RegExp(r'/+$'), '')
        : t;
  }

  /// Builds an endpoint using [Uri.replace] path segments so track ids with
  /// `/` or `?` cannot rewrite the request.
  static Uri endpoint(
    String baseUrl,
    List<String> segments, [
    Map<String, String> params = const {},
  ]) {
    final base = Uri.parse(baseUrl);
    return base.replace(
      pathSegments: [
        ...base.pathSegments.where((s) => s.isNotEmpty),
        ...segments,
      ],
      queryParameters: params.isEmpty ? null : params,
    );
  }

  /// Maps Looper's [StreamRequest] and the addon's declared `settings[]` into
  /// query parameters.
  static Map<String, String> settingsFor(
    AddonPolicy? policy,
    StreamRequest? request, {
    String? pickedQuality,
  }) {
    final params = <String, String>{};
    AddonSetting? qualitySetting;
    AddonSetting? atmosSetting;

    if (policy != null) {
      for (final s in policy.settings) {
        if (s.key == 'quality') {
          qualitySetting = s;
        } else if (s.key == 'atmos') {
          atmosSetting = s;
        } else if (s.defaultValue != null && s.defaultValue!.isNotEmpty) {
          params[s.key] = s.defaultValue!;
        }
      }
    }

    if (atmosSetting != null && atmosSetting.options.isNotEmpty) {
      final off = atmosSetting.options.firstWhere(
        (o) => RegExp(
          r'^(off|stereo|0|no|never)$',
          caseSensitive: false,
        ).hasMatch(o.value),
        orElse: () => const AddonOption(value: '0', label: 'Off'),
      );
      params['atmos'] = off.value;
    }

    if (request != null) {
      final options = qualitySetting?.options ?? const <AddonOption>[];
      String pickOption(String tier, RegExp fallbackPattern) {
        if (options.isEmpty) return tier;
        for (final o in options) {
          if (o.value.toUpperCase() == tier) return o.value;
        }
        for (final o in options) {
          if (fallbackPattern.hasMatch(o.value) ||
              fallbackPattern.hasMatch(o.label)) {
            return o.value;
          }
        }
        return options.first.value;
      }

      final q = switch (request) {
        LosslessRequest() => () {
          if (pickedQuality != null &&
              (options.isEmpty ||
                  options.any((o) => o.value == pickedQuality))) {
            return pickedQuality;
          }
          if (options.isNotEmpty) return options.first.value;
          return 'LOSSLESS';
        }(),
        BestRequest() => pickOption(
          'HIGH',
          RegExp(r'high|320|normal|standard', caseSensitive: false),
        ),
        CappedRequest(:final maxKbps) =>
          maxKbps <= 128
              ? pickOption(
                  'LOW',
                  RegExp(r'low|96|128|min|data', caseSensitive: false),
                )
              : pickOption(
                  'HIGH',
                  RegExp(r'high|320|normal|standard', caseSensitive: false),
                ),
      };
      params['quality'] = q;
    }

    return params;
  }

  Future<Map<String, dynamic>?> _getJson(
    List<String> segments, {
    Map<String, String> params = const {},
    required Duration timeout,
    required int maxBytes,
    bool allow404Null = false,
  }) async {
    final check = UrlPolicy.validate(baseUrl);
    if (!check.allowed) {
      throw AddonRejectedException(check.error ?? 'Blocked URL');
    }

    final uri = endpoint(baseUrl, segments, params);
    final key = '${segments.join('/')}|${Uri(queryParameters: params).query}';
    final existing = _inFlight[key];
    if (existing != null) {
      return await existing as Map<String, dynamic>?;
    }

    final future = _runWithRetry(
      uri,
      timeout: timeout,
      maxBytes: maxBytes,
      allow404Null: allow404Null,
    );
    _inFlight[key] = future;
    try {
      return await future;
    } finally {
      if (identical(_inFlight[key], future)) {
        _inFlight.remove(key);
      }
    }
  }

  Future<Map<String, dynamic>?> _runWithRetry(
    Uri uri, {
    required Duration timeout,
    required int maxBytes,
    required bool allow404Null,
  }) async {
    for (var attempt = 0; attempt < 3; attempt++) {
      final quiet = _quietUntil;
      if (quiet != null) {
        final wait = quiet.difference(DateTime.now());
        if (wait > Duration.zero && wait <= const Duration(seconds: 8)) {
          await Future<void>.delayed(wait);
        }
      }

      http.StreamedResponse streamed;
      try {
        final req = http.Request('GET', uri);
        req.headers['Accept'] = 'application/json';
        req.headers['User-Agent'] = _userAgent;
        streamed = await _client.send(req).timeout(timeout);
      } catch (e) {
        throw AddonUnreachableException(e.toString());
      }

      final code = streamed.statusCode;
      if (code == 404 && allow404Null) {
        await streamed.stream.drain<void>();
        return null;
      }

      if (code == 401) {
        final wwwAuth = streamed.headers['www-authenticate'] ?? '';
        await streamed.stream.drain<void>();
        if (wwwAuth.toLowerCase().contains('bitchord')) {
          throw const BitChordOnlyException();
        }
        throw const AddonRejectedException('HTTP 401');
      }

      if (code == 403) {
        await streamed.stream.drain<void>();
        throw const AddonRejectedException('HTTP 403');
      }

      if (code == 429) {
        final retryAfter = int.tryParse(streamed.headers['retry-after'] ?? '');
        await streamed.stream.drain<void>();
        if (attempt >= 2) {
          throw const AddonUnreachableException('HTTP 429 (rate limited)');
        }
        final delayMs = retryAfter != null
            ? (retryAfter * 1000).clamp(500, 8000)
            : (500 * math.pow(2, attempt)).toInt().clamp(500, 8000);
        final wait = Duration(milliseconds: delayMs);
        _quietUntil = DateTime.now().add(wait);
        await Future<void>.delayed(wait);
        continue;
      }

      if (code >= 400 && code < 500) {
        await streamed.stream.drain<void>();
        throw AddonRejectedException('HTTP $code');
      }

      if (code >= 500) {
        await streamed.stream.drain<void>();
        throw AddonUnreachableException('HTTP $code');
      }

      final bytes = <int>[];
      await for (final chunk in streamed.stream.timeout(timeout)) {
        bytes.addAll(chunk);
        if (bytes.length > maxBytes) {
          throw const AddonException('Response too large');
        }
      }
      if (bytes.isEmpty) {
        throw const AddonException('Empty response');
      }
      final text = utf8.decode(bytes, allowMalformed: true).trim();
      if (text.isEmpty) {
        throw const AddonException('Empty response');
      }
      if (text.startsWith('<!DOCTYPE') || text.startsWith('<html')) {
        throw const AddonRejectedException(
          'That link answered with a web page, not an addon',
        );
      }
      final decoded = jsonDecode(text);
      if (decoded is! Map<String, dynamic>) {
        throw const FormatException('Expected JSON object');
      }
      return decoded;
    }
    throw const AddonUnreachableException('HTTP 429');
  }

  Future<AddonPolicy> fetchManifest({bool forceRefresh = false}) async {
    final now = DateTime.now();
    final hit = _manifestCache;
    if (!forceRefresh &&
        hit != null &&
        now.difference(hit.at) < const Duration(minutes: 10)) {
      return hit.value;
    }

    final json = await _getJson(
      const ['manifest.json'],
      timeout: const Duration(seconds: 6),
      maxBytes: _maxManifestBytes,
      allow404Null: true,
    );
    if (json == null) {
      // Manifest 404 is not fatal if /search works.
      const fallback = AddonPolicy(hasManifest: false);
      _manifestCache = _Cached(fallback, now);
      return fallback;
    }
    final policy = parseAddonManifest(json);
    _manifestCache = _Cached(policy, now);
    return policy;
  }

  Future<List<AddonTrack>> search(
    String query, {
    Map<String, String> params = const {},
    String? title,
    String? artist,
  }) async {
    final allParams = {
      'q': query,
      if (title != null && title.isNotEmpty) 'title': title,
      if (artist != null && artist.isNotEmpty) 'artist': artist,
      ...params,
    };
    final cacheKey = Uri(queryParameters: allParams).query;
    final now = DateTime.now();
    final hit = _searchCache[cacheKey];
    if (hit != null && now.difference(hit.at) < const Duration(minutes: 10)) {
      return hit.value;
    }

    final json = await _getJson(
      const ['search'],
      params: allParams,
      timeout: const Duration(seconds: 8),
      maxBytes: _maxSearchBytes,
    );
    final rawTracks = json?['tracks'];
    if (rawTracks is! List) return const [];
    final tracks = <AddonTrack>[
      for (final t in rawTracks)
        if (t is Map<String, dynamic>) ?AddonTrack.fromJson(t),
    ];
    _searchCache[cacheKey] = _Cached(tracks, now);
    if (_searchCache.length > 64) {
      _searchCache.remove(_searchCache.keys.first);
    }
    return tracks;
  }

  Future<AddonStreamAnswer?> stream(
    String trackId, {
    Map<String, String> params = const {},
  }) async {
    final cacheKey = '$trackId|${Uri(queryParameters: params).query}';
    final now = DateTime.now();
    final hit = _streamCache[cacheKey];
    if (hit != null && now.difference(hit.at) < const Duration(minutes: 5)) {
      return hit.value;
    }

    final json = await _getJson(
      ['stream', trackId],
      params: params,
      timeout: const Duration(seconds: 10),
      maxBytes: _maxStreamBytes,
      allow404Null: true,
    );
    if (json == null) return null;
    final answer = parseAddonStreamAnswer(json);
    if (answer.url == null && answer.error != null) {
      LoggerHelper.write(
        '$sourceLabel (${UrlPolicy.redact(baseUrl)}): ${answer.error}',
      );
    }
    _streamCache[cacheKey] = _Cached(answer, now);
    if (_streamCache.length > 128) {
      _streamCache.remove(_streamCache.keys.first);
    }
    return answer;
  }
}
