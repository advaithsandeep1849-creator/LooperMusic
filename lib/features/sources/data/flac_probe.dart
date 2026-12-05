import 'dart:convert';
import 'dart:typed_data';

import 'package:http/http.dart' as http;
import 'package:looper_player/features/sources/domain/music_source.dart';
import 'package:looper_player/features/sources/domain/stream_format.dart';

/// Parsed FLAC STREAMINFO block (xiph.org/flac/format.html).
class FlacInfo {
  const FlacInfo(
    this.sampleRate,
    this.channels,
    this.bitsPerSample,
    this.totalSamples,
  );

  final int sampleRate;
  final int channels;
  final int bitsPerSample;
  final int totalSamples;
}

/// FLAC STREAMINFO from a file's first 42+ bytes, or null.
FlacInfo? parseStreamInfo(Uint8List b) {
  if (b.length < 42) return null;
  if (b[0] != 0x66 || b[1] != 0x4C || b[2] != 0x61 || b[3] != 0x43) {
    return null; // fLaC
  }
  if ((b[4] & 0x7F) != 0) return null; // first block must be STREAMINFO
  if ((b[5] << 16 | b[6] << 8 | b[7]) != 34) return null;
  const s = 8;
  final rate = (b[s + 10] << 12) | (b[s + 11] << 4) | (b[s + 12] >> 4);
  final channels = ((b[s + 12] >> 1) & 0x07) + 1;
  final bits = (((b[s + 12] & 0x01) << 4) | (b[s + 13] >> 4)) + 1;
  final samples =
      (b[s + 13] & 0x0F) * 0x100000000 +
      (b[s + 14] << 24 | b[s + 15] << 16 | b[s + 16] << 8 | b[s + 17]);
  if (rate == 0 || rate > 768000 || bits < 4 || bits > 32) return null;
  return FlacInfo(rate, channels, bits, samples);
}

class ProbeResult {
  const ProbeResult({
    required this.format,
    this.transport = StreamTransport.progressive,
    this.seekable = true,
    this.rejected = false,
    this.encrypted = false,
    this.rejectReason,
  });

  final StreamFormat format;
  final StreamTransport transport;
  final bool seekable;
  final bool rejected;
  final bool encrypted;
  final String? rejectReason;
}

/// Inspects the first 64+ bytes of a stream to verify its actual format.
ProbeResult probeBytes(
  Uint8List b, {
  StreamFormat claimed = const StreamFormat(),
  int? totalBytes,
  bool seekable = true,
}) {
  if (b.isEmpty) {
    return ProbeResult(
      format: claimed,
      seekable: seekable,
      rejected: true,
      rejectReason: 'empty response',
    );
  }

  // Check for HTML / JSON error pages first.
  final headText = ascii.decode(
    b.length > 64 ? b.sublist(0, 64) : b,
    allowInvalid: true,
  );
  final trimmed = headText.trimLeft().toLowerCase();
  if (trimmed.startsWith('<!doctype') ||
      trimmed.startsWith('<html') ||
      trimmed.startsWith('{')) {
    return ProbeResult(
      format: claimed,
      seekable: seekable,
      rejected: true,
      rejectReason: 'error page instead of audio',
    );
  }

  // HLS / DASH manifests
  if (trimmed.startsWith('#extm3u')) {
    return ProbeResult(
      format: claimed.copyWith(verified: false),
      transport: StreamTransport.hls,
      seekable: true,
    );
  }
  if (trimmed.startsWith('<?xml') || trimmed.startsWith('<mpd')) {
    return ProbeResult(
      format: claimed.copyWith(verified: false),
      transport: StreamTransport.dash,
      seekable: true,
    );
  }

  // FLAC
  final flac = parseStreamInfo(b);
  if (flac != null) {
    int? kbps = claimed.kbps;
    if (totalBytes != null && flac.totalSamples > 0 && flac.sampleRate > 0) {
      final sec = flac.totalSamples / flac.sampleRate;
      if (sec > 0) {
        kbps = ((totalBytes * 8) / sec / 1000).round();
      }
    }
    return ProbeResult(
      format: StreamFormat(
        codec: 'flac',
        kbps: kbps,
        sampleRateHz: flac.sampleRate,
        bitDepth: flac.bitsPerSample,
        channels: flac.channels,
        verified: true,
      ),
      seekable: seekable,
    );
  }

  // WAV: "RIFF"...."WAVE"
  if (b.length >= 12 &&
      b[0] == 0x52 &&
      b[1] == 0x49 &&
      b[2] == 0x46 &&
      b[3] == 0x46 &&
      b[8] == 0x57 &&
      b[9] == 0x41 &&
      b[10] == 0x56 &&
      b[11] == 0x45) {
    int? channels;
    int? rate;
    int? bits;
    // Standard 44-byte PCM WAV header has "fmt " at offset 12.
    if (b.length >= 36 &&
        b[12] == 0x66 &&
        b[13] == 0x6D &&
        b[14] == 0x74 &&
        b[15] == 0x20) {
      channels = b[22] | (b[23] << 8);
      rate = b[24] | (b[25] << 8) | (b[26] << 16) | (b[27] << 24);
      bits = b[34] | (b[35] << 8);
      if (rate == 0 || rate > 768000) rate = null;
      if (bits < 4 || bits > 32) bits = null;
      if (channels == 0 || channels > 16) channels = null;
    }
    return ProbeResult(
      format: StreamFormat(
        codec: 'wav',
        sampleRateHz: rate ?? claimed.sampleRateHz,
        bitDepth: bits ?? claimed.bitDepth,
        channels: channels ?? claimed.channels,
        kbps: claimed.kbps,
        verified: true,
      ),
      seekable: seekable,
    );
  }

  // AIFF: "FORM"...."AIFF" or "AIFC"
  if (b.length >= 12 &&
      b[0] == 0x46 &&
      b[1] == 0x4F &&
      b[2] == 0x52 &&
      b[3] == 0x4D &&
      b[8] == 0x41 &&
      b[9] == 0x49 &&
      b[10] == 0x46 &&
      (b[11] == 0x46 || b[11] == 0x43)) {
    return ProbeResult(
      format: claimed.copyWith(codec: 'aiff', verified: true),
      seekable: seekable,
    );
  }

  // MP3: "ID3" or frame sync 0xFF 0xE0..0xFF
  if ((b.length >= 3 && b[0] == 0x49 && b[1] == 0x44 && b[2] == 0x33) ||
      (b.length >= 2 && b[0] == 0xFF && (b[1] & 0xE0) == 0xE0)) {
    return ProbeResult(
      format: StreamFormat(
        codec: 'mp3',
        kbps: claimed.isLossless == true ? null : claimed.kbps,
        sampleRateHz: claimed.sampleRateHz,
        channels: claimed.channels,
        verified: true,
      ),
      seekable: seekable,
    );
  }

  // Ogg: "OggS" (Opus/Vorbis/FLAC-in-Ogg; cannot tell from 64 bytes)
  if (b.length >= 4 &&
      b[0] == 0x4F &&
      b[1] == 0x67 &&
      b[2] == 0x67 &&
      b[3] == 0x53) {
    return ProbeResult(
      format: claimed.copyWith(verified: false),
      seekable: seekable,
    );
  }

  // MP4 / M4A: "ftyp" at offset 4..7
  if (b.length >= 8 &&
      b[4] == 0x66 &&
      b[5] == 0x74 &&
      b[6] == 0x79 &&
      b[7] == 0x70) {
    // Refuse encrypted MP4 if enca/encv/pssh appears in the probed bytes.
    if (headText.contains('enca') ||
        headText.contains('encv') ||
        headText.contains('pssh')) {
      return ProbeResult(
        format: claimed,
        seekable: seekable,
        rejected: true,
        encrypted: true,
        rejectReason: 'encrypted MP4 stream',
      );
    }
    return ProbeResult(
      format: claimed.copyWith(verified: false),
      seekable: seekable,
    );
  }

  // Unknown container: keep claimed unverified.
  return ProbeResult(
    format: claimed.copyWith(verified: false),
    seekable: seekable,
  );
}

class _CachedProbe {
  _CachedProbe(this.result, this.at);
  final ProbeResult result;
  final DateTime at;
}

/// Probes the first 64 bytes of an addon stream URL, caching for 10 minutes.
abstract final class FlacProbe {
  static const _ttl = Duration(minutes: 10);
  static final _cache = <String, _CachedProbe>{};

  static void clearCache() => _cache.clear();

  static Future<ProbeResult> probe(
    String url, {
    Map<String, String> headers = const {},
    StreamFormat claimed = const StreamFormat(),
    http.Client? client,
  }) async {
    final now = DateTime.now();
    final hit = _cache[url];
    if (hit != null && now.difference(hit.at) < _ttl) {
      return hit.result;
    }

    final ownedClient = client == null;
    final httpClient = client ?? http.Client();
    try {
      final req = http.Request('GET', Uri.parse(url));
      req.headers.addAll(headers);
      req.headers['Range'] = 'bytes=0-63';
      final streamed = await httpClient
          .send(req)
          .timeout(const Duration(seconds: 8));
      if (streamed.statusCode >= 400) {
        await streamed.stream.drain<void>();
        return ProbeResult(
          format: claimed,
          rejected: true,
          rejectReason: 'HTTP ${streamed.statusCode}',
        );
      }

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
      await for (final chunk in streamed.stream.timeout(
        const Duration(seconds: 6),
      )) {
        builder.add(chunk);
        if (builder.length >= 64) break;
      }
      final bytes = builder.takeBytes();
      final result = probeBytes(
        bytes,
        claimed: claimed,
        totalBytes: totalBytes,
        seekable: seekable,
      );
      if (!result.rejected) {
        _cache[url] = _CachedProbe(result, now);
      }
      return result;
    } catch (e) {
      return ProbeResult(
        format: claimed,
        rejected: true,
        rejectReason: e.toString(),
      );
    } finally {
      if (ownedClient) httpClient.close();
    }
  }
}
