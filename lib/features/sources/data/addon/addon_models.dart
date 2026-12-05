import 'package:looper_player/features/library/domain/models/models.dart';
import 'package:looper_player/features/sources/data/url_policy.dart';
import 'package:looper_player/features/sources/domain/music_source.dart';
import 'package:looper_player/features/sources/domain/source_config.dart';
import 'package:looper_player/features/sources/domain/stream_format.dart';

/// Lenient boolean flag parsing matching `AddonModels.asFlag` (`docs/lossless/03`).
bool asAddonFlag(Object? raw, {bool fallback = false}) {
  if (raw == null) return fallback;
  if (raw is bool) return raw;
  if (raw is num) return raw != 0;
  final s = raw.toString().trim().toLowerCase();
  if (s.isEmpty) return fallback;
  if (s == 'true' || s == '1' || s == 'yes' || s == 'on') return true;
  if (s == 'false' || s == '0' || s == 'no' || s == 'off') return false;
  final n = num.tryParse(s);
  if (n != null) return n != 0;
  return fallback;
}

AddonPolicy parseAddonManifest(Map<String, dynamic> json) {
  final rawResources = json['resources'];
  final resources = <String>[
    if (rawResources is List)
      for (final r in rawResources) r.toString(),
  ];

  final rawSettings = json['settings'];
  final settings = <AddonSetting>[
    if (rawSettings is List)
      for (final s in rawSettings)
        if (s is Map<String, dynamic>) AddonSetting.fromJson(s),
  ];

  return AddonPolicy(
    id: json['id']?.toString(),
    name: json['name']?.toString(),
    version: json['version']?.toString(),
    resources: resources,
    settings: settings,
    allowDownloads: asAddonFlag(json['allowDownloads'], fallback: true),
    checkValidLossless: asAddonFlag(
      json['checkValidLossless'],
      fallback: false,
    ),
    bitchordAuth: asAddonFlag(json['bitchordAuth'], fallback: false),
    hasManifest: true,
  );
}

class AddonTrack {
  const AddonTrack({
    required this.id,
    required this.title,
    this.artist = '',
    this.album,
    this.durationSec,
    this.artworkURL,
    this.format,
    this.audioQuality,
    this.streamURL,
    this.isrc,
  });

  final String id;
  final String title;
  final String artist;
  final String? album;
  final int? durationSec;
  final String? artworkURL;
  final String? format;
  final String? audioQuality;
  final String? streamURL;
  final String? isrc;

  static AddonTrack? fromJson(Map<String, dynamic> json) {
    final id = json['id']?.toString().trim() ?? '';
    final title = json['title']?.toString().trim() ?? '';
    if (id.isEmpty || title.isEmpty) return null;

    int? durationSec;
    final rawDur = json['duration'];
    if (rawDur is num && rawDur > 0) {
      // Values > 36,000 are milliseconds from some upstreams.
      durationSec = rawDur > 36000 ? (rawDur / 1000).round() : rawDur.round();
    }

    String? art = json['artworkURL']?.toString().trim();
    if (art != null && !art.toLowerCase().startsWith('https://')) {
      art = null;
    }

    return AddonTrack(
      id: id,
      title: title,
      artist: json['artist']?.toString() ?? '',
      album: json['album']?.toString(),
      durationSec: durationSec,
      artworkURL: art,
      format: json['format']?.toString(),
      audioQuality: json['audioQuality']?.toString(),
      streamURL: json['streamURL']?.toString(),
      isrc: json['isrc']?.toString().trim().isEmpty == true
          ? null
          : json['isrc']?.toString().trim(),
    );
  }

  /// Tier hint for the search row chip only (`03`).
  bool get isHiResHint {
    final combined = '${audioQuality ?? ''} ${format ?? ''}'.toLowerCase();
    return combined.contains('hi-res') ||
        combined.contains('hi_res') ||
        combined.contains('hires') ||
        combined.contains('24-bit') ||
        combined.contains('24bit');
  }

  bool get isLosslessHint {
    if (isHiResHint) return true;
    final combined = '${audioQuality ?? ''} ${format ?? ''}'.toLowerCase();
    return combined.contains('lossless') ||
        combined.contains('flac') ||
        combined.contains('alac') ||
        combined.contains('wav');
  }

  Song toSong(String configId) => Song()
    ..path = SourcePath.format(configId, id)
    ..title = title
    ..artist = artist.isEmpty ? null : artist
    ..album = album
    ..duration = durationSec == null ? null : durationSec! * 1000
    ..artPath = artworkURL
    ..dateAdded = DateTime.now();
}

class AddonStreamAnswer {
  const AddonStreamAnswer({
    this.url,
    this.format = const StreamFormat(),
    this.transport = StreamTransport.progressive,
    this.encrypted = false,
    this.isAtmos = false,
    this.error,
  });

  final String? url;
  final StreamFormat format;
  final StreamTransport transport;
  final bool encrypted;
  final bool isAtmos;
  final String? error;
}

const _knownCodecs = {
  'flac',
  'alac',
  'wav',
  'aiff',
  'ape',
  'wv',
  'dsf',
  'dff',
  'mp3',
  'aac',
  'opus',
  'vorbis',
  'ogg',
};

final _atmosPattern = RegExp(
  r'atmos|dolby|eac3[_-]?joc|ec-?3',
  caseSensitive: false,
);
final _khzPattern = RegExp(r'(\d+(?:\.\d+)?)\s*kHz', caseSensitive: false);
final _bitPattern = RegExp(r'(\d{1,2})\s*-?\s*bit', caseSensitive: false);
final _kbpsPattern = RegExp(r'(\d{2,4})\s*kbps', caseSensitive: false);

AddonStreamAnswer parseAddonStreamAnswer(Map<String, dynamic> json) {
  final rawUrl = json['url']?.toString().trim();
  final error = json['error']?.toString();

  final rawEncrypted = json['encrypted'];
  var encrypted = false;
  if (rawEncrypted is bool) {
    encrypted = rawEncrypted;
  } else if (rawEncrypted != null) {
    final s = rawEncrypted.toString().trim().toLowerCase();
    encrypted = s.isNotEmpty && s != 'false' && s != 'none';
  }

  final codecField = (json['codec'] ?? json['fileCodec'])
      ?.toString()
      .trim()
      .toLowerCase();
  final containerField = (json['container'] ?? json['containerFormat'])
      ?.toString()
      .trim()
      .toLowerCase();
  final mimeField = json['mimeType']?.toString().trim().toLowerCase();
  final qualityLabel = json['quality']?.toString() ?? '';
  final audioQuality = json['audioQuality']?.toString() ?? '';
  final combinedLabels = '$qualityLabel $audioQuality ${codecField ?? ''}';

  final isAtmos = _atmosPattern.hasMatch(combinedLabels);

  String? codec;
  if (codecField != null && _knownCodecs.contains(codecField)) {
    codec = codecField;
  } else if (containerField != null &&
      const {'flac', 'wav', 'mp3', 'aiff'}.contains(containerField)) {
    codec = containerField;
  } else if (mimeField != null && mimeField.startsWith('audio/')) {
    final sub = mimeField.substring(6).split(';').first.trim();
    if (sub == 'mpeg') {
      codec = 'mp3';
    } else if (_knownCodecs.contains(sub)) {
      codec = sub;
    }
  } else if (combinedLabels.toLowerCase().contains('lossless')) {
    codec = 'flac';
  } else if (rawUrl != null && rawUrl.isNotEmpty) {
    final path = (Uri.tryParse(rawUrl)?.path ?? rawUrl).toLowerCase();
    for (final c in _knownCodecs) {
      if (path.endsWith('.$c')) {
        codec = c;
        break;
      }
    }
  }

  int? sampleRateHz;
  final rawRate = json['sampleRate'];
  if (rawRate is num && rawRate > 0) {
    sampleRateHz = rawRate < 1000 ? (rawRate * 1000).round() : rawRate.round();
  } else {
    final m = _khzPattern.firstMatch(combinedLabels);
    if (m != null) {
      final v = double.tryParse(m.group(1)!);
      if (v != null && v > 0) sampleRateHz = (v * 1000).round();
    }
  }

  int? bitDepth;
  final rawBits = json['bitDepth'];
  if (rawBits is num && rawBits >= 8 && rawBits <= 32) {
    bitDepth = rawBits.round();
  } else {
    final m = _bitPattern.firstMatch(combinedLabels);
    if (m != null) {
      final v = int.tryParse(m.group(1)!);
      if (v != null && v >= 8 && v <= 32) bitDepth = v;
    }
  }

  int? kbps;
  final rawBr = json['bitrate'];
  if (rawBr is num && rawBr > 0) {
    kbps = rawBr > 3000 ? (rawBr / 1000).round() : rawBr.round();
  } else {
    final m = _kbpsPattern.firstMatch(combinedLabels);
    if (m != null) {
      kbps = int.tryParse(m.group(1)!);
    }
  }

  final channels = (json['channels'] as num?)?.toInt();

  final transportHint =
      '${json['manifest'] ?? ''} ${json['mediaType'] ?? ''} ${json['format'] ?? ''} ${mimeField ?? ''}'
          .toLowerCase();
  var transport = StreamTransport.progressive;
  if (transportHint.contains('hls') ||
      transportHint.contains('m3u8') ||
      transportHint.contains('mpegurl')) {
    transport = StreamTransport.hls;
  } else if (transportHint.contains('dash') ||
      transportHint.contains('mpd') ||
      transportHint.contains('dash+xml')) {
    transport = StreamTransport.dash;
  }

  final validUrl =
      rawUrl != null &&
          rawUrl.isNotEmpty &&
          UrlPolicy.isAllowedStreamUrl(rawUrl)
      ? rawUrl
      : null;

  return AddonStreamAnswer(
    url: validUrl,
    format: StreamFormat(
      codec: codec,
      kbps: kbps,
      sampleRateHz: sampleRateHz,
      bitDepth: bitDepth,
      channels: channels,
      verified: false,
    ),
    transport: transport,
    encrypted: encrypted,
    isAtmos: isAtmos,
    error: error,
  );
}
