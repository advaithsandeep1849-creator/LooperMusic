import 'dart:io';

import 'package:looper_player/features/online/data/internet_archive_client.dart';
import 'package:looper_player/features/online/data/recording_identifier.dart';
import 'package:looper_player/features/online/domain/audio_source_provider.dart';

typedef InternetArchiveClientFactory = InternetArchiveClient Function();

/// Search/discovery result for UI presentation of eligible Internet Archive
/// FLAC items.
class InternetArchiveDiscoveryResult {
  const InternetArchiveDiscoveryResult({
    required this.identifier,
    required this.title,
    required this.itemUrl,
    required this.licenseSummary,
    this.creator,
    this.album,
    this.year,
    this.licenseUrl,
    this.rights,
    this.collections = const [],
  });

  final String identifier;
  final String title;
  final String itemUrl;
  final String licenseSummary;
  final String? creator;
  final String? album;
  final int? year;
  final String? licenseUrl;
  final String? rights;
  final List<String> collections;
}

/// No-account [AudioSourceProvider] for eligible Creative Commons and Public
/// Domain original FLAC recordings hosted on the Internet Archive.
class InternetArchiveProvider implements AudioSourceProvider {
  InternetArchiveProvider({
    RecordingIdentifier? identifier,
    InternetArchiveClientFactory? clientFactory,
  }) : _identifier = identifier ?? const RecordingIdentifier(),
       _clientFactory = clientFactory ?? _defaultClientFactory;

  final RecordingIdentifier _identifier;
  final InternetArchiveClientFactory _clientFactory;

  final Map<
    String,
    ({
      ArchiveItemMetadata item,
      ArchiveFileEntry file,
      Uri fileUri,
    })
  >
  _resolvedCache = {};

  static InternetArchiveClient _defaultClientFactory() => InternetArchiveClient();

  @override
  String get id => 'internet_archive';

  @override
  String get displayName => 'Internet Archive';

  @override
  Set<AudioFormat> get supportedFormats => const {AudioFormat.flac};

  @override
  bool get supportsIsrcSearch => false;

  @override
  bool get requiresAuth => false;

  /// Builds a composite `sourceTrackId` encoding both the Archive item
  /// identifier and the URL-encoded original FLAC filename (no whitespace).
  static String encodeSourceTrackId(String identifier, String fileName) =>
      '$identifier::${Uri.encodeComponent(fileName)}';

  /// Parses a composite `sourceTrackId` back into `(identifier, fileName)`.
  static ({String identifier, String fileName})? decodeSourceTrackId(
    String sourceTrackId,
  ) {
    final sep = sourceTrackId.indexOf('::');
    if (sep <= 0 || sep + 2 >= sourceTrackId.length) return null;
    final rawName = sourceTrackId.substring(sep + 2);
    final decodedName = Uri.decodeComponent(rawName);
    return (
      identifier: sourceTrackId.substring(0, sep),
      fileName: decodedName,
    );
  }

  /// Searches Internet Archive audio items and filters out restricted or
  /// ambiguously licensed items.
  Future<List<InternetArchiveDiscoveryResult>> searchEligibleRecordings({
    required String title,
    String? artist,
    String? collection,
    int page = 1,
    int rows = 15,
  }) async {
    final client = _clientFactory();
    try {
      final pageResult = await client.searchAudio(
        title: title,
        artist: artist,
        collection: collection,
        page: page,
        rows: rows,
      );
      final results = <InternetArchiveDiscoveryResult>[];
      for (final item in pageResult.items) {
        if (item.accessRestricted) continue;
        final license = evaluateArchiveLicense(
          licenseUrl: item.licenseUrl,
          rights: item.rights,
        );
        if (!license.isEligible) continue;
        results.add(
          InternetArchiveDiscoveryResult(
            identifier: item.identifier,
            title: item.title,
            itemUrl: item.itemUrl,
            licenseSummary: license.summary,
            creator: item.creator,
            album: item.album,
            year: item.year,
            licenseUrl: license.licenseUrl,
            rights: license.rights,
            collections: item.collections,
          ),
        );
      }
      return results;
    } finally {
      client.close();
    }
  }

  @override
  Future<SourceMatch?> resolveMatch(
    RecordingQuery query,
    CancellationToken cancel,
  ) async {
    if (cancel.isCancelled) return null;
    if (query.preferredFormat != AudioFormat.flac) return null;

    final client = _clientFactory();
    try {
      // Direct identifier::filename resolution (e.g., resumed/recovered job).
      final directRef = decodeSourceTrackId(query.requestId);
      if (directRef != null) {
        final item = await client.getItemMetadata(directRef.identifier);
        if (cancel.isCancelled || !item.isAvailable || !item.license.isEligible) {
          return null;
        }
        final exactFile = item.files.where(
          (f) => f.name == directRef.fileName && f.isOriginalFlac,
        );
        if (exactFile.isEmpty) return null;
        final file = exactFile.first;
        final fileUri = item.buildFileUri(file.name);
        final trackId = encodeSourceTrackId(item.identifier, file.name);
        _resolvedCache[trackId] = (item: item, file: file, fileUri: fileUri);
        return _toSourceMatch(item, file, trackId);
      }

      final page = await client.searchAudio(
        title: query.title,
        artist: query.artist,
        rows: 15,
      );
      if (cancel.isCancelled || page.items.isEmpty) return null;

      final eligibleItems = page.items.where((item) {
        if (item.accessRestricted) return false;
        return evaluateArchiveLicense(
          licenseUrl: item.licenseUrl,
          rights: item.rights,
        ).isEligible;
      }).toList();
      if (eligibleItems.isEmpty) return null;

      final candidates = [
        for (final item in eligibleItems)
          RecordingCandidate(
            title: item.title,
            artist: item.creator,
            album: item.album,
            sourceTrackId: item.identifier,
          ),
      ];

      final selection = _identifier.identifyBest(
        RecordingCandidate.fromQuery(query),
        candidates,
      );

      // Try the top accepted candidate first, then fall back to other eligible
      // candidates if the top item lacks an original FLAC file.
      final orderedIds = <String>[
        if (selection.decision == MatchDecision.accept &&
            selection.bestMatch?.candidate.sourceTrackId != null)
          selection.bestMatch!.candidate.sourceTrackId!,
        for (final item in eligibleItems)
          if (item.identifier != selection.bestMatch?.candidate.sourceTrackId)
            item.identifier,
      ];
      if (selection.decision != MatchDecision.accept) return null;

      for (final identifier in orderedIds) {
        if (cancel.isCancelled) return null;
        final item = await client.getItemMetadata(identifier);
        if (!item.isAvailable || !item.license.isEligible) continue;

        final file = client.selectOriginalFlac(
          item,
          preferredTitle: query.title,
        );
        if (file == null) continue;

        final fileUri = item.buildFileUri(file.name);
        final trackId = encodeSourceTrackId(item.identifier, file.name);
        _resolvedCache[trackId] = (item: item, file: file, fileUri: fileUri);
        return _toSourceMatch(item, file, trackId);
      }
      return null;
    } finally {
      client.close();
    }
  }

  SourceMatch _toSourceMatch(
    ArchiveItemMetadata item,
    ArchiveFileEntry file,
    String trackId,
  ) {
    final durationMs = file.durationSeconds != null
        ? (file.durationSeconds! * 1000).round()
        : null;
    return SourceMatch(
      providerId: id,
      sourceTrackId: trackId,
      sourceServerId: 'archive.org',
      format: AudioFormat.flac,
      title: file.title ?? item.title,
      artist: file.artist ?? item.creator,
      album: file.album ?? item.album,
      durationMs: durationMs,
      year: item.year,
    );
  }

  @override
  Future<SourceDownloadResult> download(
    SourceMatch match,
    File partialFile, {
    int resumeFromByte = 0,
    required void Function(double progress) onProgress,
    required CancellationToken cancel,
  }) => downloadResumable(
    match,
    partialFile,
    resumeFromByte: resumeFromByte,
    onProgress: onProgress,
    cancel: cancel,
  );

  /// Resumable download with Archive MD5/SHA-1 checksum verification and
  /// metadata/provenance preservation.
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
    })? onTransferMetadata,
    required void Function(double progress) onProgress,
    required CancellationToken cancel,
  }) async {
    if (cancel.isCancelled) throw const DownloadCancelledException();

    final client = _clientFactory();
    try {
      var cached = _resolvedCache[match.sourceTrackId];
      if (cached == null) {
        final decoded = decodeSourceTrackId(match.sourceTrackId);
        if (decoded == null) {
          throw InternetArchiveException(
            'Invalid Internet Archive sourceTrackId: ${match.sourceTrackId}',
          );
        }
        final item = await client.getItemMetadata(decoded.identifier);
        if (!item.isAvailable || !item.license.isEligible) {
          throw InternetArchiveException(
            'Internet Archive item ${decoded.identifier} is unavailable or not eligibly licensed',
          );
        }
        final file = item.files.firstWhere(
          (f) => f.name == decoded.fileName && f.isOriginalFlac,
          orElse: () => throw InternetArchiveException(
            'Original FLAC file ${decoded.fileName} not found in ${decoded.identifier}',
          ),
        );
        cached = (
          item: item,
          file: file,
          fileUri: item.buildFileUri(file.name),
        );
        _resolvedCache[match.sourceTrackId] = cached;
      }

      final transfer = await client.downloadFile(
        fileUri: cached.fileUri,
        partialFile: partialFile,
        resumeFromByte: resumeFromByte,
        expectedMd5: cached.file.md5,
        expectedSha1: cached.file.sha1,
        expectedEtag: expectedEtag,
        expectedLastModified: expectedLastModified,
        expectedTotalBytes: expectedTotalBytes ?? cached.file.sizeBytes,
        onTransferMetadata: onTransferMetadata,
        onProgress: onProgress,
        cancel: cancel,
      );

      final durationMs = cached.file.durationSeconds != null
          ? (cached.file.durationSeconds! * 1000).round()
          : match.durationMs;

      final hasChecksum =
          (cached.file.md5 != null && cached.file.md5!.trim().isNotEmpty) ||
          (cached.file.sha1 != null && cached.file.sha1!.trim().isNotEmpty);

      return SourceDownloadResult(
        partialFile: partialFile,
        format: AudioFormat.flac,
        sourceProvider: id,
        sourceServerId: 'archive.org',
        originalFormat: 'flac',
        provenanceStatus: hasChecksum
            ? 'archive_original_checksum_verified'
            : 'archive_original_no_checksum',
        verificationStatus: 'unverified',
        title: cached.file.title ?? match.title,
        artist: cached.file.artist ?? match.artist ?? cached.item.creator,
        album: cached.file.album ?? match.album ?? cached.item.album,
        durationMs: durationMs,
        year: cached.item.year ?? match.year,
        downloadedBytes: transfer.downloadedBytes,
        expectedBytes: transfer.expectedBytes,
        etag: transfer.etag,
        lastModified: transfer.lastModified,
      );
    } finally {
      client.close();
    }
  }
}
