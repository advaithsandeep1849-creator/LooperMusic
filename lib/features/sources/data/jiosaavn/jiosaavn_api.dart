import 'dart:convert';

import 'package:http/http.dart' as http;
import 'package:looper_player/features/sources/data/jiosaavn/jiosaavn_crypto.dart';
import 'package:looper_player/features/sources/domain/music_source.dart';

class JioSaavnTrack {
  const JioSaavnTrack({
    required this.id,
    required this.title,
    required this.artist,
    required this.mediaTemplate,
    this.album,
    this.durationSec,
    this.artUrl,
    this.has320 = false,
  });

  final String id;
  final String title;
  final String artist;
  final String? album;
  final int? durationSec;
  final String? artUrl;

  /// Decrypted `..._96.mp4` URL; [JioSaavnApi.variantUrl] picks the bitrate.
  final String mediaTemplate;
  final bool has320;
}

/// JioSaavn's public web API (`docs/lossless/19`). Design from Stash
/// (GPL-3.0) `JioSaavnClient.kt`: native `api.php`, DES media URL,
/// `_96/_160/_320` variants on `aac.saavncdn.com`, Range probe before play.
class JioSaavnApi {
  JioSaavnApi({http.Client? client}) : _client = client ?? http.Client();

  final http.Client _client;

  static const _base = 'https://www.jiosaavn.com/api.php';
  static const _cdnHost = 'aac.saavncdn.com';
  static const _timeout = Duration(seconds: 6);
  static const _headers = {
    'Accept': 'application/json',
    'Referer': 'https://www.jiosaavn.com/',
    'User-Agent':
        'Mozilla/5.0 (Linux; Android 14) AppleWebKit/537.36 '
        '(KHTML, like Gecko) Chrome/124.0 Mobile Safari/537.36',
  };

  Uri _uri(String call, Map<String, String> extra) => Uri.parse(_base).replace(
    queryParameters: {
      '__call': call,
      '_format': 'json',
      '_marker': '0',
      'ctx': 'web6dot0',
      ...extra,
    },
  );

  Future<Map<String, dynamic>> _get(Uri uri) async {
    final res = await _client.get(uri, headers: _headers).timeout(_timeout);
    if (res.statusCode != 200) {
      throw http.ClientException('JioSaavn HTTP ${res.statusCode}', uri);
    }
    final body = jsonDecode(utf8.decode(res.bodyBytes));
    if (body is! Map<String, dynamic>) {
      throw http.ClientException('JioSaavn: unexpected response', uri);
    }
    return body;
  }

  Future<List<JioSaavnTrack>> search(String query, {int limit = 10}) async {
    final body = await _get(
      _uri('search.getResults', {
        'q': query,
        'p': '1',
        'n': limit.clamp(1, 20).toString(),
      }),
    );
    final results = body['results'];
    if (results is! List) return const [];
    return [
      for (final r in results)
        if (r is Map<String, dynamic>) ?_parse(r),
    ];
  }

  Future<JioSaavnTrack?> details(String id) async {
    final body = await _get(_uri('song.getDetails', {'pids': id}));
    final songs = body['songs'];
    final raw = songs is List && songs.isNotEmpty ? songs.first : body[id];
    return raw is Map<String, dynamic> ? _parse(raw) : null;
  }

  /// Stash's probe: 206 for `bytes=0-4095` and an MP4 `ftyp` box at byte 4.
  /// Weeds out dead CDN links before mpv opens them.
  Future<bool> isPlayable(String url) async {
    final uri = Uri.tryParse(url);
    if (uri == null || uri.scheme != 'https' || uri.host != _cdnHost) {
      return false;
    }
    final req = http.Request('GET', uri)..headers['Range'] = 'bytes=0-4095';
    final res = await _client.send(req).timeout(_timeout);
    if (res.statusCode != 206 ||
        !(res.headers['content-range'] ?? '').toLowerCase().startsWith(
          'bytes 0-',
        )) {
      await res.stream.drain<void>().catchError((_) {});
      return false;
    }
    final head = <int>[];
    await for (final chunk in res.stream.timeout(_timeout)) {
      head.addAll(chunk);
      if (head.length >= 8) break;
    }
    return head.length >= 8 && ascii.decode(head.sublist(4, 8)) == 'ftyp';
  }

  /// [template] re-pointed at [kbps]; null unless it is an https AAC CDN URL.
  static String? variantUrl(String template, int kbps) {
    final uri = Uri.tryParse(template);
    if (uri == null || uri.scheme != 'https' || uri.host != _cdnHost) {
      return null;
    }
    final re = RegExp(r'_(?:12|48|96|160|320)(?=\.(?:mp4|aac|mp3)$)');
    if (!re.hasMatch(template)) return null;
    return template.replaceFirst(re, '_$kbps');
  }

  /// JioSaavn is lossy only: lossless and best both get its top 320 kbps
  /// copy, and the resolver ranks a real lossless hit above it.
  static int kbpsFor(StreamRequest request) => switch (request) {
    LosslessRequest() || BestRequest() => 320,
    CappedRequest(:final maxKbps) =>
      maxKbps >= 320
          ? 320
          : maxKbps >= 160
          ? 160
          : 96,
  };

  static JioSaavnTrack? _parse(Map<String, dynamic> r) {
    final id = r['id']?.toString() ?? '';
    final title = _decode(r['song']?.toString() ?? r['title']?.toString());
    final media = JioSaavnCrypto.decryptMediaUrl(
      r['encrypted_media_url']?.toString() ??
          (r['more_info'] is Map
              ? (r['more_info'] as Map)['encrypted_media_url']?.toString() ?? ''
              : ''),
    );
    if (id.isEmpty || title.isEmpty || media == null) return null;
    final image = r['image']?.toString();
    return JioSaavnTrack(
      id: id,
      title: title,
      artist: _decode(
        r['primary_artists']?.toString() ?? r['singers']?.toString(),
      ),
      album: _decode(r['album']?.toString()).isEmpty
          ? null
          : _decode(r['album']?.toString()),
      durationSec: int.tryParse(r['duration']?.toString() ?? ''),
      artUrl: image == null || image.isEmpty
          ? null
          : image
                .replaceAll(RegExp(r'(?:50|150)x(?:50|150)'), '500x500')
                .replaceFirst(RegExp(r'^http://'), 'https://'),
      has320: r['320kbps']?.toString().toLowerCase() == 'true',
      mediaTemplate: media,
    );
  }

  static String _decode(String? s) => (s ?? '')
      .replaceAll('&amp;', '&')
      .replaceAll('&quot;', '"')
      .replaceAll('&#039;', "'")
      .replaceAll('&apos;', "'")
      .replaceAll('&lt;', '<')
      .replaceAll('&gt;', '>')
      .trim();
}
