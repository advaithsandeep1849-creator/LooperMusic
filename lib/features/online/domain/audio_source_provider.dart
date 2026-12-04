import 'dart:io';

/// Audio formats supported by [AudioSourceProvider] implementations.
enum AudioFormat {
  flac('flac'),
  aac('m4a'),
  opus('webm'),
  alac('m4a'),
  wav('wav'),
  mp3('mp3');

  const AudioFormat(this.extension);

  /// File extension without leading dot.
  final String extension;
}

/// Thrown by an [AudioSourceProvider] when a transfer is cooperatively
/// cancelled via [CancellationToken].
class DownloadCancelledException implements Exception {
  const DownloadCancelledException();

  @override
  String toString() => 'Download cancelled';
}

/// Lightweight cooperative cancellation token passed to providers.
class CancellationToken {
  CancellationToken(this._isCancelled);

  final bool Function() _isCancelled;

  bool get isCancelled => _isCancelled();
}

/// Canonical track query passed to [AudioSourceProvider.resolveMatch].
class RecordingQuery {
  const RecordingQuery({
    required this.requestId,
    required this.title,
    this.artist,
    this.album,
    this.durationMs,
    this.year,
    this.isrc,
    this.videoId,
    this.thumbnail,
    this.preferredFormat = AudioFormat.aac,
    this.allowLossyFallback = true,
  });

  /// Stable queue identifier (e.g. YouTube `videoId` or ISRC/provider key).
  final String requestId;
  final String title;
  final String? artist;
  final String? album;
  final int? durationMs;
  final int? year;
  final String? isrc;
  final String? videoId;
  final String? thumbnail;
  final AudioFormat preferredFormat;
  final bool allowLossyFallback;
}

/// A candidate recording resolved by an [AudioSourceProvider].
class SourceMatch {
  const SourceMatch({
    required this.providerId,
    required this.sourceTrackId,
    required this.format,
    required this.title,
    this.sourceServerId,
    this.artist,
    this.album,
    this.durationMs,
    this.year,
    this.isrc,
    this.bitDepth,
    this.sampleRate,
    this.thumbnail,
  });

  final String providerId;
  final String sourceTrackId;
  final String? sourceServerId;
  final AudioFormat format;
  final String title;
  final String? artist;
  final String? album;
  final int? durationMs;
  final int? year;
  final String? isrc;
  final int? bitDepth;
  final int? sampleRate;
  final String? thumbnail;
}

/// Result returned by [AudioSourceProvider.download] into a `.partial` file.
class SourceDownloadResult {
  const SourceDownloadResult({
    required this.partialFile,
    required this.format,
    required this.sourceProvider,
    required this.originalFormat,
    required this.provenanceStatus,
    required this.verificationStatus,
    required this.title,
    this.sourceServerId,
    this.artist,
    this.album,
    this.durationMs,
    this.year,
    this.isrc,
    this.bitDepth,
    this.sampleRate,
    this.thumbnail,
    this.artPath,
    this.coverBytes,
    this.coverMimeType,
    this.lyrics,
    this.downloadedBytes,
    this.expectedBytes,
    this.etag,
    this.lastModified,
  });

  final File partialFile;
  final AudioFormat format;
  final String sourceProvider;
  final String? sourceServerId;
  final String originalFormat;
  final String provenanceStatus;
  final String verificationStatus;
  final String title;
  final String? artist;
  final String? album;
  final int? durationMs;
  final int? year;
  final String? isrc;
  final int? bitDepth;
  final int? sampleRate;
  final String? thumbnail;
  final String? artPath;
  final List<int>? coverBytes;
  final String? coverMimeType;
  final String? lyrics;
  final int? downloadedBytes;
  final int? expectedBytes;
  final String? etag;
  final String? lastModified;
}

/// Common interface for authorized audio download providers.
abstract interface class AudioSourceProvider {
  String get id;
  String get displayName;
  Set<AudioFormat> get supportedFormats;
  bool get supportsIsrcSearch;
  bool get requiresAuth;

  /// Resolves a matching track on this provider, or `null` if unavailable.
  Future<SourceMatch?> resolveMatch(
    RecordingQuery query,
    CancellationToken cancel,
  );

  /// Downloads the matched audio into [partialFile] and reports byte/fraction
  /// progress via [onProgress] (`0.0` to `1.0`).
  Future<SourceDownloadResult> download(
    SourceMatch match,
    File partialFile, {
    int resumeFromByte = 0,
    required void Function(double progress) onProgress,
    required CancellationToken cancel,
  });
}

/// Ordered registry of available [AudioSourceProvider]s.
class AudioSourceRegistry {
  AudioSourceRegistry(List<AudioSourceProvider> providers)
    : _providers = List.unmodifiable(providers);

  final List<AudioSourceProvider> _providers;

  List<AudioSourceProvider> get providers => _providers;

  AudioSourceProvider? byId(String id) {
    for (final p in _providers) {
      if (p.id == id) return p;
    }
    return null;
  }
}
