import 'dart:convert';
import 'dart:math';

import 'package:crypto/crypto.dart';
import 'package:http/http.dart' as http;
import 'package:looper_player/features/sources/data/url_policy.dart';
import 'package:looper_player/features/sources/domain/music_source.dart';
import 'package:looper_player/features/sources/domain/stream_format.dart';

class SubsonicSong {
  const SubsonicSong({
    required this.id,
    required this.title,
    this.artist = '',
    this.album,
    this.durationSec,
    this.coverArtId,
    this.suffix,
    this.bitRateKbps,
    this.samplingRateHz,
    this.bitDepth,
    this.channelCount,
    this.track,
    this.year,
    this.genre,
    this.isrc,
  });

  final String id;
  final String title;
  final String artist;
  final String? album;
  final int? durationSec;
  final String? coverArtId;
  final String? suffix;
  final int? bitRateKbps;
  final int? samplingRateHz;
  final int? bitDepth;
  final int? channelCount;
  final int? track;
  final int? year;
  final String? genre;
  final String? isrc;

  StreamFormat toStreamFormat() {
    final codec = suffix?.toLowerCase();
    return StreamFormat(
      codec: (codec == null || codec.isEmpty) ? null : codec,
      kbps: bitRateKbps,
      sampleRateHz: samplingRateHz,
      bitDepth: bitDepth,
      channels: channelCount,
      // Server metadata comes from the user's own files.
      verified: true,
    );
  }

  factory SubsonicSong.fromJson(Map<String, dynamic> json) {
    return SubsonicSong(
      id: json['id']?.toString() ?? '',
      title: json['title']?.toString() ?? '',
      artist: json['artist']?.toString() ?? '',
      album: json['album']?.toString(),
      durationSec: (json['duration'] as num?)?.toInt(),
      coverArtId: json['coverArt']?.toString(),
      suffix: json['suffix']?.toString(),
      bitRateKbps: (json['bitRate'] as num?)?.toInt(),
      samplingRateHz: (json['samplingRate'] as num?)?.toInt(),
      bitDepth: (json['bitDepth'] as num?)?.toInt(),
      channelCount: (json['channelCount'] as num?)?.toInt(),
      track: (json['track'] as num?)?.toInt(),
      year: (json['year'] as num?)?.toInt(),
      genre: json['genre']?.toString(),
      isrc: _parseIsrc(json['isrc']),
    );
  }

  static String? _parseIsrc(Object? raw) {
    if (raw is List && raw.isNotEmpty) {
      final first = raw.first?.toString().trim();
      return (first == null || first.isEmpty) ? null : first;
    }
    final s = raw?.toString().trim();
    return (s == null || s.isEmpty) ? null : s;
  }
}

/// Subsonic / OpenSubsonic REST client (`docs/online/19`, `docs/lossless/04`).
class SubsonicApi {
  SubsonicApi({
    required this.baseUrl,
    required this.username,
    required this.secret,
    this.isApiKey = false,
    http.Client? client,
  }) : _client = client ?? http.Client();

  static const _apiVersion = '1.16.1';
  static const _clientName = 'LooperMusic';

  final String baseUrl;
  final String username;
  final String secret;
  final bool isApiKey;
  final http.Client _client;

  static String _randomSalt() {
    final rng = Random.secure();
    const chars = 'abcdefghijklmnopqrstuvwxyz0123456789';
    return List.generate(12, (_) => chars[rng.nextInt(chars.length)]).join();
  }

  /// Computes Subsonic token `md5(password + salt)`.
  static String tokenFor(String password, String salt) =>
      md5.convert(utf8.encode('$password$salt')).toString();

  Map<String, String> _authParams() {
    if (isApiKey) {
      return {
        'apiKey': secret,
        'v': _apiVersion,
        'c': _clientName,
        'f': 'json',
      };
    }
    final salt = _randomSalt();
    return {
      'u': username,
      't': tokenFor(secret, salt),
      's': salt,
      'v': _apiVersion,
      'c': _clientName,
      'f': 'json',
    };
  }

  Uri endpoint(String method, [Map<String, String> extra = const {}]) {
    final normalized = baseUrl.trim().replaceAll(RegExp(r'/+$'), '');
    final base = Uri.parse(normalized);
    final segments = [
      ...base.pathSegments.where((s) => s.isNotEmpty),
      'rest',
      '$method.view',
    ];
    return base.replace(
      pathSegments: segments,
      queryParameters: {..._authParams(), ...extra},
    );
  }

  String streamUrl(String songId, {int? maxBitRateKbps, String? format}) {
    final params = <String, String>{'id': songId};
    if (format != null) {
      params['format'] = format;
    } else {
      params['format'] = 'raw';
    }
    if (maxBitRateKbps != null) {
      params['maxBitRate'] = '$maxBitRateKbps';
    }
    return endpoint('stream', params).toString();
  }

  String downloadUrl(String songId) =>
      endpoint('download', {'id': songId}).toString();

  String coverArtUrl(String coverArtId, {int size = 500}) =>
      endpoint('getCoverArt', {'id': coverArtId, 'size': '$size'}).toString();

  Future<Map<String, dynamic>> _get(
    String method, [
    Map<String, String> params = const {},
    Duration timeout = const Duration(seconds: 8),
  ]) async {
    final check = UrlPolicy.validate(baseUrl);
    if (!check.allowed) {
      throw StateError(check.error ?? 'Blocked URL');
    }
    final uri = endpoint(method, params);
    final res = await _client.get(uri).timeout(timeout);
    if (res.statusCode == 401 || res.statusCode == 403) {
      throw SubsonicAuthException('HTTP ${res.statusCode}');
    }
    if (res.statusCode >= 400) {
      throw SubsonicHttpException('HTTP ${res.statusCode}');
    }
    final decoded = jsonDecode(res.body);
    if (decoded is! Map<String, dynamic>) {
      throw const FormatException('Invalid Subsonic JSON');
    }
    final root = decoded['subsonic-response'];
    if (root is! Map<String, dynamic>) {
      throw const FormatException('Missing subsonic-response');
    }
    if (root['status']?.toString() != 'ok') {
      final err = root['error'];
      final code = err is Map ? (err['code'] as num?)?.toInt() : null;
      final msg = err is Map ? err['message']?.toString() : null;
      if (code == 40 || code == 41 || code == 50) {
        throw SubsonicAuthException(msg ?? 'Authentication failed');
      }
      throw SubsonicHttpException(msg ?? 'Subsonic error ${code ?? ''}');
    }
    return root;
  }

  Future<SourceHealth> ping() async {
    try {
      final root = await _get('ping', const {}, const Duration(seconds: 6));
      final serverVersion = root['serverVersion']?.toString();
      final type = root['type']?.toString();
      final detail = [
        if (type != null && type.isNotEmpty) type,
        if (serverVersion != null && serverVersion.isNotEmpty) serverVersion,
      ].join(' · ');
      return HealthOk(detail.isEmpty ? null : detail);
    } on SubsonicAuthException catch (e) {
      return HealthRejected(e.message);
    } on StateError catch (e) {
      return HealthRejected(e.message);
    } catch (e) {
      return HealthUnreachable(e.toString());
    }
  }

  Future<List<SubsonicSong>> search3(
    String query, {
    int songCount = 25,
  }) async {
    final root = await _get('search3', {
      'query': query,
      'songCount': '$songCount',
      'albumCount': '0',
      'artistCount': '0',
    });
    final sr = root['searchResult3'];
    if (sr is! Map<String, dynamic>) return const [];
    final rawSongs = sr['song'];
    if (rawSongs is! List) return const [];
    return [
      for (final s in rawSongs)
        if (s is Map<String, dynamic>) SubsonicSong.fromJson(s),
    ].where((s) => s.id.isNotEmpty && s.title.isNotEmpty).toList();
  }

  Future<SubsonicSong?> getSong(String songId) async {
    try {
      final root = await _get('getSong', {'id': songId});
      final raw = root['song'];
      if (raw is Map<String, dynamic>) {
        final s = SubsonicSong.fromJson(raw);
        return s.id.isNotEmpty ? s : null;
      }
      return null;
    } catch (_) {
      return null;
    }
  }
}

class SubsonicAuthException implements Exception {
  const SubsonicAuthException(this.message);
  final String message;
  @override
  String toString() => message;
}

class SubsonicHttpException implements Exception {
  const SubsonicHttpException(this.message);
  final String message;
  @override
  String toString() => message;
}
