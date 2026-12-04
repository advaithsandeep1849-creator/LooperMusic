import 'package:looper_player/features/playback/data/audio_analyzer.dart';

/// Audio format metadata for a stream, matching BitChord's `StreamFormat`.
///
/// Every field is nullable: null means "not stated", never a guess.
class StreamFormat {
  const StreamFormat({
    this.codec,
    this.kbps,
    this.sampleRateHz,
    this.bitDepth,
    this.channels,
    this.verified = false,
  });

  /// Lowercase codec name: `flac`, `alac`, `wav`, `aiff`, `mp3`, `aac`, `opus`, `vorbis`, etc.
  final String? codec;
  final int? kbps;
  final int? sampleRateHz;
  final int? bitDepth;
  final int? channels;

  /// True when the numbers came from the stream's bytes (or a trusted local
  /// server / YouTube format table), not an unverified JSON claim.
  final bool verified;

  static const _losslessCodecs = {
    'flac',
    'alac',
    'wav',
    'aiff',
    'ape',
    'wv',
    'dsf',
    'dff',
    'pcm',
  };

  /// Whether [codec] is lossless. `null` when [codec] is unknown.
  bool? get isLossless {
    final c = codec?.toLowerCase();
    if (c == null || c.isEmpty) return null;
    return _losslessCodecs.contains(c);
  }

  /// Whether this stream qualifies as Hi-Res (lossless with >= 24-bit or > 48 kHz).
  bool get isHiRes =>
      isLossless == true &&
      ((bitDepth ?? 0) >= 24 || (sampleRateHz ?? 0) > 48000);

  StreamFormat copyWith({
    String? codec,
    int? kbps,
    int? sampleRateHz,
    int? bitDepth,
    int? channels,
    bool? verified,
  }) {
    return StreamFormat(
      codec: codec ?? this.codec,
      kbps: kbps ?? this.kbps,
      sampleRateHz: sampleRateHz ?? this.sampleRateHz,
      bitDepth: bitDepth ?? this.bitDepth,
      channels: channels ?? this.channels,
      verified: verified ?? this.verified,
    );
  }

  /// Converts to [AudioAnalysis] so the quality badge and details sheet treat
  /// a source stream like a file.
  AudioAnalysis toAnalysis(int? durationMs) {
    final c = (codec ?? 'AUDIO').toUpperCase();
    return AudioAnalysis(
      codec: c,
      container: c,
      sampleRate: sampleRateHz ?? 0,
      channels: channels ?? 2,
      bitrate: (kbps ?? 0) * 1000,
      bitsPerSample: bitDepth ?? 0,
      duration: (durationMs ?? 0) / 1000.0,
    );
  }

  /// Returns true if [a] is strictly better quality than [b].
  /// Lossless beats lossy; among lossless, bit depth then sample rate;
  /// among lossy, kbps.
  static bool isBetter(StreamFormat a, StreamFormat? b) {
    if (b == null) return true;
    final aLossless = a.isLossless == true;
    final bLossless = b.isLossless == true;
    if (aLossless != bLossless) return aLossless;
    if (aLossless) {
      final depth = (a.bitDepth ?? 0).compareTo(b.bitDepth ?? 0);
      if (depth != 0) return depth > 0;
      final rate = (a.sampleRateHz ?? 0).compareTo(b.sampleRateHz ?? 0);
      if (rate != 0) return rate > 0;
      return false;
    }
    return (a.kbps ?? 0) > (b.kbps ?? 0);
  }

  @override
  String toString() =>
      'StreamFormat(codec: $codec, kbps: $kbps, rate: $sampleRateHz, depth: $bitDepth, ch: $channels, verified: $verified)';
}
