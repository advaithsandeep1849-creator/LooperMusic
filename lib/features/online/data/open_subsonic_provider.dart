import 'dart:io';

import 'package:looper_player/features/online/data/open_subsonic_client.dart';
import 'package:looper_player/features/online/data/recording_identifier.dart';
import 'package:looper_player/features/online/data/server_credentials_store.dart';
import 'package:looper_player/features/online/domain/audio_source_provider.dart';

typedef OpenSubsonicClientFactory =
    OpenSubsonicClient Function(
      OpenSubsonicServerConfig config,
      OpenSubsonicCredentials credentials,
    );

/// Authorized [AudioSourceProvider] backed by an OpenSubsonic / Navidrome server.
class OpenSubsonicProvider implements AudioSourceProvider {
  OpenSubsonicProvider({
    ServerCredentialsStore? credentialsStore,
    RecordingIdentifier? identifier,
    OpenSubsonicClientFactory? clientFactory,
  }) : _credentialsStore = credentialsStore ?? ServerCredentialsStore.instance,
       _identifier = identifier ?? const RecordingIdentifier(),
       _clientFactory = clientFactory ?? _defaultClientFactory;

  final ServerCredentialsStore _credentialsStore;
  final RecordingIdentifier _identifier;
  final OpenSubsonicClientFactory _clientFactory;

  // Remembers matched server song metadata for the active match so download()
  // can preserve bitDepth/sampleRate/originalFormat without inventing values.
  final Map<String, ({OpenSubsonicServerConfig config, OpenSubsonicSong song})>
  _resolvedCache = {};

  static OpenSubsonicClient _defaultClientFactory(
    OpenSubsonicServerConfig config,
    OpenSubsonicCredentials credentials,
  ) => OpenSubsonicClient(config: config, credentials: credentials);

  @override
  String get id => 'opensubsonic';

  @override
  String get displayName => 'OpenSubsonic / Navidrome';

  @override
  Set<AudioFormat> get supportedFormats => const {
    AudioFormat.flac,
    AudioFormat.mp3,
    AudioFormat.aac,
    AudioFormat.opus,
    AudioFormat.wav,
  };

  @override
  bool get supportsIsrcSearch => true;

  @override
  bool get requiresAuth => true;

  @override
  Future<SourceMatch?> resolveMatch(
    RecordingQuery query,
    CancellationToken cancel,
  ) async {
    if (cancel.isCancelled) return null;

    final config = await _credentialsStore.getActiveServer();
    if (config == null) return null;
    final credentials = await _credentialsStore.getCredentials(config.serverId);
    if (credentials == null || !credentials.hasSecret) return null;

    if (cancel.isCancelled) return null;
    final client = _clientFactory(config, credentials);
    try {
      final searchTerm =
          (query.artist != null && query.artist!.trim().isNotEmpty)
          ? '${query.artist!.trim()} ${query.title.trim()}'
          : query.title.trim();
      var songs = await client.search3(searchTerm);
      if (songs.isEmpty &&
          query.artist != null &&
          query.artist!.trim().isNotEmpty) {
        songs = await client.search3(query.title.trim());
      }
      if (cancel.isCancelled || songs.isEmpty) return null;

      final requireFlac =
          query.preferredFormat == AudioFormat.flac &&
          !query.allowLossyFallback;
      final filtered = <OpenSubsonicSong>[];
      for (final s in songs) {
        if (s.id.isEmpty || s.title.isEmpty) continue;
        if (requireFlac && _isExplicitlyNonFlac(s)) continue;
        filtered.add(s);
      }
      if (filtered.isEmpty) return null;

      final candidates = [
        for (final s in filtered)
          RecordingCandidate(
            title: s.title,
            artist: s.artist,
            album: s.album,
            durationMs: s.durationMs,
            isrc: s.isrc,
            sourceTrackId: s.id,
          ),
      ];

      final selection = _identifier.identifyBest(
        RecordingCandidate.fromQuery(query),
        candidates,
      );
      if (selection.decision != MatchDecision.accept ||
          selection.bestMatch == null) {
        return null;
      }

      final winningId = selection.bestMatch!.candidate.sourceTrackId;
      var winningSong = filtered.firstWhere((s) => s.id == winningId);

      // Fetch full track details via getSong when optional fields like ISRC or
      // bitDepth/samplingRate were omitted from search3 results.
      if (winningSong.isrc == null ||
          winningSong.bitDepth == null ||
          winningSong.samplingRate == null) {
        try {
          final detailed = await client.getSong(winningSong.id);
          if (detailed != null) {
            winningSong = detailed;
          }
        } on OpenSubsonicAuthException {
          rethrow;
        } on OpenSubsonicException {
          // Non-fatal: keep search3 metadata if getSong is unavailable.
        }
      }

      if (cancel.isCancelled) return null;
      if (requireFlac && _isExplicitlyNonFlac(winningSong)) return null;

      final format = _mapSongFormat(winningSong) ?? query.preferredFormat;
      _resolvedCache['${config.serverId}:${winningSong.id}'] = (
        config: config,
        song: winningSong,
      );

      return SourceMatch(
        providerId: id,
        sourceTrackId: winningSong.id,
        sourceServerId: config.serverId,
        format: format,
        title: winningSong.title,
        artist: winningSong.artist,
        album: winningSong.album,
        durationMs: winningSong.durationMs,
        year: winningSong.year,
        isrc: RecordingIdentifier.normalizeIsrc(winningSong.isrc),
        bitDepth: winningSong.bitDepth,
        sampleRate: winningSong.samplingRate,
      );
    } finally {
      client.close();
    }
  }

  @override
  Future<SourceDownloadResult> download(
    SourceMatch match,
    File partialFile, {
    int resumeFromByte = 0,
    required void Function(double progress) onProgress,
    required CancellationToken cancel,
  }) {
    return downloadResumable(
      match,
      partialFile,
      resumeFromByte: resumeFromByte,
      onProgress: onProgress,
      cancel: cancel,
    );
  }

  /// Resumable download entrypoint supporting `If-Range` (`ETag` /
  /// `Last-Modified`), expected byte total validation, and live transfer
  /// metadata persistence callbacks.
  Future<SourceDownloadResult> downloadResumable(
    SourceMatch match,
    File partialFile, {
    int resumeFromByte = 0,
    String? expectedEtag,
    String? expectedLastModified,
    int? expectedTotalBytes,
    void Function({
      int? downloadedBytes,
      int? expectedBytes,
      String? etag,
      String? lastModified,
    })?
    onTransferMetadata,
    required void Function(double progress) onProgress,
    required CancellationToken cancel,
    bool preservePartialOnCancel = false,
  }) async {
    if (cancel.isCancelled) {
      throw const DownloadCancelledException();
    }

    final cacheKey = match.sourceServerId != null
        ? '${match.sourceServerId}:${match.sourceTrackId}'
        : null;
    final cached = cacheKey != null ? _resolvedCache.remove(cacheKey) : null;
    final OpenSubsonicServerConfig? config;
    if (cached != null) {
      config = cached.config;
    } else if (match.sourceServerId != null) {
      final state = await _credentialsStore.loadState();
      config = state.servers
          .where((s) => s.serverId == match.sourceServerId)
          .firstOrNull;
    } else {
      config = await _credentialsStore.getActiveServer();
    }

    if (config == null) {
      throw const OpenSubsonicAuthException(
        'No OpenSubsonic server configured for this track',
      );
    }
    final credentials = await _credentialsStore.getCredentials(config.serverId);
    if (credentials == null || !credentials.hasSecret) {
      throw const OpenSubsonicAuthException(
        'Missing credentials for configured OpenSubsonic server',
      );
    }

    final client = _clientFactory(config, credentials);
    final OpenSubsonicStreamResult streamResult;
    try {
      final requireFlac = match.format == AudioFormat.flac;
      streamResult = await client.streamTrack(
        match.sourceTrackId,
        partialFile,
        requireFlac: requireFlac,
        resumeFromByte: resumeFromByte,
        expectedEtag: expectedEtag,
        expectedLastModified: expectedLastModified,
        expectedTotalBytes: expectedTotalBytes,
        onTransferMetadata: onTransferMetadata,
        cancel: cancel,
        preservePartialOnCancel: preservePartialOnCancel,
        onProgress: (received, total) {
          if (total != null && total > 0) {
            onProgress(((received / total) * 0.85).clamp(0.0, 0.85));
          }
        },
      );
    } finally {
      client.close();
    }

    if (cancel.isCancelled) {
      throw const DownloadCancelledException();
    }
    onProgress(0.85);

    final actualFormat = streamResult.detectedFormat ?? match.format;
    final reportedSuffix = cached?.song.suffix;
    final originalFormat = streamResult.hasFlacSignature
        ? 'flac'
        : (reportedSuffix ?? actualFormat.extension);
    final provenanceStatus = streamResult.hasFlacSignature
        ? 'server_reported_original'
        : 'transcoded';

    return SourceDownloadResult(
      partialFile: partialFile,
      format: actualFormat,
      sourceProvider: id,
      sourceServerId: config.serverId,
      originalFormat: originalFormat,
      provenanceStatus: provenanceStatus,
      verificationStatus: 'unverified_header_only',
      title: match.title,
      artist: match.artist,
      album: match.album,
      durationMs: match.durationMs,
      year: match.year,
      isrc: match.isrc ?? cached?.song.isrc,
      bitDepth: match.bitDepth ?? cached?.song.bitDepth,
      sampleRate: match.sampleRate ?? cached?.song.samplingRate,
      thumbnail: match.thumbnail,
      downloadedBytes: streamResult.totalBytesOnDisk,
      expectedBytes: streamResult.expectedTotalBytes,
      etag: streamResult.etag,
      lastModified: streamResult.lastModified,
    );
  }

  static bool _isExplicitlyNonFlac(OpenSubsonicSong song) {
    final suffix = song.suffix?.toLowerCase();
    if (suffix != null && suffix.isNotEmpty && suffix != 'flac') {
      return true;
    }
    final ct = song.contentType?.toLowerCase();
    if (ct != null &&
        ct.isNotEmpty &&
        !ct.contains('flac') &&
        ct != 'application/octet-stream') {
      return true;
    }
    return false;
  }

  static AudioFormat? _mapSongFormat(OpenSubsonicSong song) {
    switch (song.suffix?.toLowerCase()) {
      case 'flac':
        return AudioFormat.flac;
      case 'mp3':
        return AudioFormat.mp3;
      case 'm4a':
      case 'aac':
        return AudioFormat.aac;
      case 'opus':
      case 'ogg':
      case 'webm':
        return AudioFormat.opus;
      case 'wav':
        return AudioFormat.wav;
      case 'alac':
        return AudioFormat.alac;
      default:
        return null;
    }
  }
}
