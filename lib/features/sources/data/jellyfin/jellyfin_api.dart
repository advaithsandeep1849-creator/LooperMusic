import 'dart:convert';

import 'package:http/http.dart' as http;
import 'package:looper_player/features/sources/data/url_policy.dart';
import 'package:looper_player/features/sources/domain/music_source.dart';
import 'package:looper_player/features/sources/domain/stream_format.dart';

class JellyfinTrack {
  const JellyfinTrack({
    required this.id,
    required this.name,
    this.artist = '',
    this.album,
    this.durationMs,
    this.codec,
    this.bitrateKbps,
    this.sampleRateHz,
    this.bitDepth,
    this.channels,
    this.isrc,
  });

  final String id;
  final String name;
  final String artist;
  final String? album;
  final int? durationMs;
  final String? codec;
  final int? bitrateKbps;
  final int? sampleRateHz;
  final int? bitDepth;
  final int? channels;
  final String? isrc;

  StreamFormat toStreamFormat() => StreamFormat(
        codec: codec?.toLowerCase(),
        kbps: bitrateKbps,
        sampleRateHz: sampleRateHz,
        bitDepth: bitDepth,
        channels: channels,
        verified: true,
      );

  factory JellyfinTrack.fromJson(Map<String, dynamic> json) {
    final artists = json['Artists'];
    final artist = artists is List && artists.isNotEmpty
        ? artists.map((e) => e.toString()).join(', ')
        : (json['AlbumArtist']?.toString() ?? '');
    final ticks = (json['RunTimeTicks'] as num?)?.toInt();
    final durationMs = ticks != null && ticks > 0 ? ticks ~/ 10000 : null;

    String? codec;
    int? bitrateKbps;
    int? sampleRateHz;
    int? bitDepth;
    int? channels;

    final sources = json['MediaSources'];
    if (sources is List && sources.isNotEmpty) {
      final first = sources.first;
      if (first is Map<String, dynamic>) {
        final streams = first['MediaStreams'];
        if (streams is List) {
          for (final st in streams) {
            if (st is Map<String, dynamic> && st['Type'] == 'Audio') {
              codec = st['Codec']?.toString();
              final br = (st['BitRate'] as num?)?.toInt();
              if (br != null && br > 0) bitrateKbps = br ~/ 1000;
              sampleRateHz = (st['SampleRate'] as num?)?.toInt();
              bitDepth = (st['BitDepth'] as num?)?.toInt();
              channels = (st['Channels'] as num?)?.toInt();
              break;
            }
          }
        }
      }
    }

    final providerIds = json['ProviderIds'];
    String? isrc;
    if (providerIds is Map) {
      isrc = (providerIds['Isrc'] ?? providerIds['isrc'])?.toString().trim();
      if (isrc != null && isrc.isEmpty) isrc = null;
    }

    return JellyfinTrack(
      id: json['Id']?.toString() ?? '',
      name: json['Name']?.toString() ?? '',
      artist: artist,
      album: json['Album']?.toString(),
      durationMs: durationMs,
      codec: codec,
      bitrateKbps: bitrateKbps,
      sampleRateHz: sampleRateHz,
      bitDepth: bitDepth,
      channels: channels,
      isrc: isrc,
    );
  }
}

/// Jellyfin REST client (`docs/online/19` §8, `docs/lossless/04`).
class JellyfinApi {
  JellyfinApi({
    required this.baseUrl,
    required this.accessToken,
    http.Client? client,
  }) : _client = client ?? http.Client();

  final String baseUrl;
  final String accessToken;
  final http.Client _client;

  static const _authHeaderValue =
      'MediaBrowser Client="LooperMusic", Device="Looper", DeviceId="looper", Version="1.0"';

  Map<String, String> get authHeaders => {
        'X-Emby-Authorization': _authHeaderValue,
        if (accessToken.isNotEmpty) 'X-Emby-Token': accessToken,
      };

  Uri _uri(String path, [Map<String, String> params = const {}]) {
    final normalized = baseUrl.trim().replaceAll(RegExp(r'/+$'), '');
    final base = Uri.parse(normalized);
    final segs = [
      ...base.pathSegments.where((s) => s.isNotEmpty),
      ...path.split('/').where((s) => s.isNotEmpty),
    ];
    return base.replace(
      pathSegments: segs,
      queryParameters: params.isEmpty ? null : params,
    );
  }

  /// Authenticates with username + password and returns an access token.
  static Future<String> authenticate({
    required String baseUrl,
    required String username,
    required String password,
    http.Client? client,
  }) async {
    final check = UrlPolicy.validate(baseUrl);
    if (!check.allowed) {
      throw StateError(check.error ?? 'Blocked URL');
    }
    final own = client == null;
    final c = client ?? http.Client();
    try {
      final normalized = baseUrl.trim().replaceAll(RegExp(r'/+$'), '');
      final base = Uri.parse(normalized);
      final uri = base.replace(
        pathSegments: [
          ...base.pathSegments.where((s) => s.isNotEmpty),
          'Users',
          'AuthenticateByName',
        ],
      );
      final res = await c
          .post(
            uri,
            headers: {
              'Content-Type': 'application/json',
              'X-Emby-Authorization': _authHeaderValue,
            },
            body: jsonEncode({'Username': username, 'Pw': password}),
          )
          .timeout(const Duration(seconds: 8));
      if (res.statusCode == 401 || res.statusCode == 403) {
        throw Exception('Invalid username or password');
      }
      if (res.statusCode >= 400) {
        throw Exception('HTTP ${res.statusCode}');
      }
      final json = jsonDecode(res.body) as Map<String, dynamic>;
      final token = json['AccessToken']?.toString();
      if (token == null || token.isEmpty) {
        throw Exception('No AccessToken returned');
      }
      return token;
    } finally {
      if (own) c.close();
    }
  }

  Future<SourceHealth> ping() async {
    final check = UrlPolicy.validate(baseUrl);
    if (!check.allowed) {
      return HealthRejected(check.error ?? 'Blocked URL');
    }
    try {
      final res = await _client
          .get(_uri('System/Info'), headers: authHeaders)
          .timeout(const Duration(seconds: 6));
      if (res.statusCode == 401 || res.statusCode == 403) {
        return HealthRejected('HTTP ${res.statusCode}');
      }
      if (res.statusCode >= 400) {
        return HealthUnreachable('HTTP ${res.statusCode}');
      }
      final json = jsonDecode(res.body) as Map<String, dynamic>;
      final name = json['ServerName']?.toString();
      final ver = json['Version']?.toString();
      final detail = [
        if (name != null && name.isNotEmpty) name,
        if (ver != null && ver.isNotEmpty) ver,
      ].join(' · ');
      return HealthOk(detail.isEmpty ? null : detail);
    } catch (e) {
      return HealthUnreachable(e.toString());
    }
  }

  Future<List<JellyfinTrack>> search(String query, {int limit = 25}) async {
    final check = UrlPolicy.validate(baseUrl);
    if (!check.allowed) return const [];
    final res = await _client
        .get(
          _uri('Items', {
            'searchTerm': query,
            'IncludeItemTypes': 'Audio',
            'Recursive': 'true',
            'Fields': 'MediaSources',
            'Limit': '$limit',
          }),
          headers: authHeaders,
        )
        .timeout(const Duration(seconds: 8));
    if (res.statusCode >= 400) {
      throw Exception('HTTP ${res.statusCode}');
    }
    final json = jsonDecode(res.body) as Map<String, dynamic>;
    final items = json['Items'];
    if (items is! List) return const [];
    return [
      for (final i in items)
        if (i is Map<String, dynamic>) JellyfinTrack.fromJson(i),
    ].where((t) => t.id.isNotEmpty && t.name.isNotEmpty).toList();
  }

  String streamUrl(String itemId, {int? maxBitRateBps}) {
    if (maxBitRateBps == null) {
      return _uri('Audio/$itemId/stream', {
        'static': 'true',
        if (accessToken.isNotEmpty) 'api_key': accessToken,
      }).toString();
    }
    return _uri('Audio/$itemId/universal', {
      'AudioCodec': 'opus',
      'MaxStreamingBitrate': '$maxBitRateBps',
      if (accessToken.isNotEmpty) 'api_key': accessToken,
    }).toString();
  }

  String imageUrl(String itemId) =>
      _uri('Items/$itemId/Images/Primary', {'maxWidth': '500'}).toString();
}
