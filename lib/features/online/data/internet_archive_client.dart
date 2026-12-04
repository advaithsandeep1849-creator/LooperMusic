import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:http/http.dart' as http;
import 'package:looper_player/features/online/domain/audio_source_provider.dart';

/// Exception thrown by [InternetArchiveClient] for API, licensing,
/// transport, or checksum failures.
class InternetArchiveException implements Exception {
  const InternetArchiveException(
    this.message, {
    this.statusCode,
    this.isRetryable = false,
  });

  final String message;
  final int? statusCode;
  final bool isRetryable;

  @override
  String toString() => 'InternetArchiveException($message)';
}

/// Classification of an Internet Archive file entry.
enum ArchiveFileClassification {
  originalFlac,
  derivedFlac,
  otherAudio,
  metadataOrChecksum,
}

/// Normalized licensing evaluation for an Internet Archive item.
class ArchiveLicenseInfo {
  const ArchiveLicenseInfo({
    required this.isEligible,
    required this.summary,
    this.requiresAttribution = false,
    this.nonCommercial = false,
    this.licenseUrl,
    this.rights,
    this.reason,
  });

  final bool isEligible;
  final String summary;
  final bool requiresAttribution;
  final bool nonCommercial;
  final String? licenseUrl;
  final String? rights;
  final String? reason;
}

/// Summary record returned by `advancedsearch.php`.
class ArchiveSearchItem {
  const ArchiveSearchItem({
    required this.identifier,
    required this.title,
    this.creator,
    this.album,
    this.year,
    this.collections = const [],
    this.licenseUrl,
    this.rights,
    this.accessRestricted = false,
  });

  final String identifier;
  final String title;
  final String? creator;
  final String? album;
  final int? year;
  final List<String> collections;
  final String? licenseUrl;
  final String? rights;
  final bool accessRestricted;

  String get itemUrl => 'https://archive.org/details/${Uri.encodeComponent(identifier)}';
}

/// Paginated response from `advancedsearch.php`.
class ArchiveSearchPage {
  const ArchiveSearchPage({
    required this.items,
    required this.numFound,
    required this.page,
    required this.rows,
  });

  final List<ArchiveSearchItem> items;
  final int numFound;
  final int page;
  final int rows;

  bool get hasMore => page * rows < numFound;
}

/// File entry from `https://archive.org/metadata/{identifier}`.
class ArchiveFileEntry {
  const ArchiveFileEntry({
    required this.name,
    required this.source,
    required this.format,
    required this.classification,
    this.sizeBytes,
    this.md5,
    this.sha1,
    this.title,
    this.artist,
    this.album,
    this.track,
    this.durationSeconds,
    this.originalSourceFile,
  });

  final String name;
  final String source;
  final String format;
  final ArchiveFileClassification classification;
  final int? sizeBytes;
  final String? md5;
  final String? sha1;
  final String? title;
  final String? artist;
  final String? album;
  final String? track;
  final double? durationSeconds;
  final String? originalSourceFile;

  bool get isOriginalFlac =>
      classification == ArchiveFileClassification.originalFlac;
}

/// Parsed item metadata from `https://archive.org/metadata/{identifier}`.
class ArchiveItemMetadata {
  const ArchiveItemMetadata({
    required this.identifier,
    required this.title,
    required this.license,
    required this.files,
    this.creator,
    this.album,
    this.year,
    this.collections = const [],
    this.server,
    this.dir,
    this.isDark = false,
    this.accessRestricted = false,
  });

  final String identifier;
  final String title;
  final String? creator;
  final String? album;
  final int? year;
  final List<String> collections;
  final ArchiveLicenseInfo license;
  final List<ArchiveFileEntry> files;
  final String? server;
  final String? dir;
  final bool isDark;
  final bool accessRestricted;

  String get itemUrl => 'https://archive.org/details/${Uri.encodeComponent(identifier)}';

  bool get isAvailable => !isDark && !accessRestricted;

  /// Builds a safe HTTPS download URI for [fileName] within this item.
  Uri buildFileUri(String fileName) {
    if (!_isSafeArchiveFileName(fileName)) {
      throw InternetArchiveException('Unsafe archive filename: $fileName');
    }
    final encodedSegments = fileName
        .split('/')
        .where((s) => s.isNotEmpty)
        .map(Uri.encodeComponent)
        .join('/');

    final cleanServer = server?.trim();
    final cleanDir = dir?.trim();
    if (cleanServer != null &&
        cleanServer.isNotEmpty &&
        cleanDir != null &&
        cleanDir.isNotEmpty &&
        cleanDir.startsWith('/')) {
      final normalizedDir =
          cleanDir.endsWith('/') ? cleanDir.substring(0, cleanDir.length - 1) : cleanDir;
      return Uri.parse('https://$cleanServer$normalizedDir/$encodedSegments');
    }
    return Uri.parse(
      'https://archive.org/download/${Uri.encodeComponent(identifier)}/$encodedSegments',
    );
  }
}

/// Evaluates Internet Archive item-level licensing metadata conservatively.
///
/// Only items with explicit, unambiguous Creative Commons or Public Domain
/// licensing are marked eligible. Missing, empty, ambiguous, or conflicting
/// rights are rejected.
ArchiveLicenseInfo evaluateArchiveLicense({
  String? licenseUrl,
  String? rights,
}) {
  final rawUrl = licenseUrl?.trim();
  final rawRights = rights?.trim();
  final lowerUrl = rawUrl?.toLowerCase() ?? '';
  final lowerRights = rawRights?.toLowerCase() ?? '';

  if (lowerRights.contains('all rights reserved') ||
      lowerRights.contains('in copyright') ||
      lowerRights.contains('permission required') ||
      lowerRights.contains('restricted') ||
      (lowerRights.contains('copyright') &&
          !lowerRights.contains('creative commons') &&
          !lowerRights.contains('public domain') &&
          !lowerRights.contains('no copyright'))) {
    return ArchiveLicenseInfo(
      isEligible: false,
      summary: rawRights ?? rawUrl ?? 'Restricted',
      licenseUrl: rawUrl,
      rights: rawRights,
      reason: 'Item rights indicate restricted or copyrighted material',
    );
  }

  if (lowerUrl.isNotEmpty) {
    final parsed = Uri.tryParse(lowerUrl);
    final host = parsed?.host ?? '';
    final path = parsed?.path ?? '';
    final isCcHost =
        host == 'creativecommons.org' || host.endsWith('.creativecommons.org');
    if (!isCcHost) {
      return ArchiveLicenseInfo(
        isEligible: false,
        summary: rawUrl!,
        licenseUrl: rawUrl,
        rights: rawRights,
        reason: 'Unrecognized or non-open license URL',
      );
    }

    final pdMatch = RegExp(r'^/publicdomain/(zero|mark)/').firstMatch(path);
    if (pdMatch != null) {
      if (lowerRights.contains('non-commercial') ||
          lowerRights.contains('noncommercial')) {
        return ArchiveLicenseInfo(
          isEligible: false,
          summary: rawRights ?? rawUrl!,
          licenseUrl: rawUrl,
          rights: rawRights,
          reason: 'Conflicting license URL and rights metadata',
        );
      }
      final label = pdMatch.group(1) == 'zero'
          ? 'CC0 (Public Domain)'
          : 'Public Domain Mark';
      return ArchiveLicenseInfo(
        isEligible: true,
        summary: label,
        requiresAttribution: false,
        nonCommercial: false,
        licenseUrl: rawUrl,
        rights: rawRights,
      );
    }

    final ccMatch = RegExp(
      r'^/licenses/(by(?:-nc)?(?:-sa|-nd)?)(?:/([0-9.]+))?',
    ).firstMatch(path);
    if (ccMatch != null) {
      final slug = ccMatch.group(1)!;
      final version = ccMatch.group(2);
      final isNc = slug.contains('-nc');
      if (lowerRights.contains('public domain') ||
          (!isNc &&
              (lowerRights.contains('non-commercial') ||
                  lowerRights.contains('noncommercial')))) {
        return ArchiveLicenseInfo(
          isEligible: false,
          summary: rawRights ?? rawUrl!,
          licenseUrl: rawUrl,
          rights: rawRights,
          reason: 'Conflicting license URL and rights metadata',
        );
      }
      final label =
          'CC ${slug.toUpperCase()}${version != null ? ' $version' : ''}';
      return ArchiveLicenseInfo(
        isEligible: true,
        summary: label,
        requiresAttribution: true,
        nonCommercial: isNc,
        licenseUrl: rawUrl,
        rights: rawRights,
      );
    }

    return ArchiveLicenseInfo(
      isEligible: false,
      summary: rawUrl!,
      licenseUrl: rawUrl,
      rights: rawRights,
      reason: 'Unsupported Creative Commons license variant',
    );
  }

  if (lowerRights.isNotEmpty) {
    final isPd = lowerRights.contains('public domain') ||
        RegExp(r'\bcc0\b').hasMatch(lowerRights);
    if (isPd &&
        !lowerRights.contains('non-commercial') &&
        !lowerRights.contains('noncommercial')) {
      return ArchiveLicenseInfo(
        isEligible: true,
        summary: rawRights!,
        requiresAttribution: false,
        nonCommercial: false,
        licenseUrl: rawUrl,
        rights: rawRights,
      );
    }
    final isCcBy = lowerRights.contains('creative commons') ||
        RegExp(r'\bcc[-\s]?by\b').hasMatch(lowerRights);
    if (isCcBy) {
      final isNc = lowerRights.contains('nc') ||
          lowerRights.contains('non-commercial') ||
          lowerRights.contains('noncommercial');
      return ArchiveLicenseInfo(
        isEligible: true,
        summary: rawRights!,
        requiresAttribution: true,
        nonCommercial: isNc,
        licenseUrl: rawUrl,
        rights: rawRights,
      );
    }
    return ArchiveLicenseInfo(
      isEligible: false,
      summary: rawRights!,
      licenseUrl: rawUrl,
      rights: rawRights,
      reason: 'Ambiguous rights statement',
    );
  }

  return const ArchiveLicenseInfo(
    isEligible: false,
    summary: 'Unspecified',
    reason: 'Missing license and rights metadata',
  );
}

bool _isSafeArchiveFileName(String name) {
  final trimmed = name.trim();
  if (trimmed.isEmpty) return false;
  if (trimmed.contains('\\') || trimmed.contains('\u0000')) return false;
  if (trimmed.startsWith('/')) return false;
  final segments = trimmed.split('/');
  for (final seg in segments) {
    if (seg.isEmpty || seg == '.' || seg == '..') return false;
  }
  return true;
}

/// Official Internet Archive REST API client (`advancedsearch.php` &
/// `metadata/{identifier}` + resumable HTTP file downloads).
class InternetArchiveClient {
  InternetArchiveClient({
    http.Client? httpClient,
    Duration requestTimeout = const Duration(seconds: 20),
    Duration downloadTimeout = const Duration(minutes: 5),
  }) : _httpClient = httpClient ?? http.Client(),
       _ownsClient = httpClient == null,
       _requestTimeout = requestTimeout,
       _downloadTimeout = downloadTimeout;

  final http.Client _httpClient;
  final bool _ownsClient;
  final Duration _requestTimeout;
  final Duration _downloadTimeout;

  static const Set<String> _metadataExtensions = {
    '.xml',
    '.sqlite',
    '.json',
    '.txt',
    '.md5',
    '.sha1',
    '.ffp',
    '.png',
    '.jpg',
    '.jpeg',
    '.gif',
    '.torrent',
    '.m3u',
    '.cue',
    '.log',
  };

  /// Searches Internet Archive audio items via `advancedsearch.php`.
  Future<ArchiveSearchPage> searchAudio({
    required String title,
    String? artist,
    String? collection,
    int page = 1,
    int rows = 20,
  }) async {
    final cleanTitle = _escapeLucene(title.trim());
    if (cleanTitle.isEmpty) {
      return ArchiveSearchPage(items: const [], numFound: 0, page: page, rows: rows);
    }

    final safePage = page < 1 ? 1 : page;
    final safeRows = rows.clamp(1, 50);
    final clauses = <String>['mediatype:(audio)'];
    final cleanArtist = _escapeLucene(artist?.trim() ?? '');
    if (cleanArtist.isNotEmpty) {
      clauses.add('(title:($cleanTitle) OR creator:($cleanArtist))');
    } else {
      clauses.add('title:($cleanTitle)');
    }
    final cleanCollection = _escapeLucene(collection?.trim() ?? '');
    if (cleanCollection.isNotEmpty) {
      clauses.add('collection:($cleanCollection)');
    }

    final uri = Uri.https('archive.org', '/advancedsearch.php', {
      'q': clauses.join(' AND '),
      'fl[]': [
        'identifier',
        'title',
        'creator',
        'album',
        'year',
        'date',
        'collection',
        'licenseurl',
        'rights',
        'access-restricted-item',
      ],
      'rows': '$safeRows',
      'page': '$safePage',
      'output': 'json',
    });

    final response = await _getJson(uri);
    final respObj = response['response'];
    if (respObj is! Map<String, dynamic>) {
      throw const InternetArchiveException('Malformed advancedsearch response');
    }
    final numFound = _asInt(respObj['numFound']) ?? 0;
    final rawDocs = respObj['docs'];
    if (rawDocs is! List) {
      return ArchiveSearchPage(
        items: const [],
        numFound: numFound,
        page: safePage,
        rows: safeRows,
      );
    }

    final items = <ArchiveSearchItem>[];
    for (final raw in rawDocs) {
      if (raw is! Map<String, dynamic>) continue;
      final id = _asString(raw['identifier']);
      final itemTitle = _asString(raw['title']);
      if (id == null || id.isEmpty || itemTitle == null || itemTitle.isEmpty) {
        continue;
      }
      items.add(
        ArchiveSearchItem(
          identifier: id,
          title: itemTitle,
          creator: _asString(raw['creator']),
          album: _asString(raw['album']),
          year: _parseYear(raw['year'] ?? raw['date']),
          collections: _asStringList(raw['collection']),
          licenseUrl: _asString(raw['licenseurl']),
          rights: _asString(raw['rights']),
          accessRestricted: _asBool(raw['access-restricted-item']),
        ),
      );
    }

    return ArchiveSearchPage(
      items: items,
      numFound: numFound,
      page: safePage,
      rows: safeRows,
    );
  }

  /// Fetches and parses item metadata from `https://archive.org/metadata/{identifier}`.
  Future<ArchiveItemMetadata> getItemMetadata(String identifier) async {
    final cleanId = identifier.trim();
    if (cleanId.isEmpty) {
      throw const InternetArchiveException('Missing archive identifier');
    }
    final uri = Uri.https(
      'archive.org',
      '/metadata/${Uri.encodeComponent(cleanId)}',
    );
    final json = await _getJson(uri);

    final isDark = _asBool(json['is_dark']);
    final meta = json['metadata'];
    if (meta is! Map<String, dynamic>) {
      throw InternetArchiveException(
        'Missing or malformed item metadata for $cleanId',
      );
    }

    final resolvedId = _asString(meta['identifier']) ?? cleanId;
    final title = _asString(meta['title']) ?? resolvedId;
    final licenseUrl = _asString(meta['licenseurl']);
    final rights = _asString(meta['rights']);
    final accessRestricted = _asBool(meta['access-restricted-item']);

    final rawFiles = json['files'];
    final files = <ArchiveFileEntry>[];
    if (rawFiles is List) {
      for (final rawFile in rawFiles) {
        if (rawFile is! Map<String, dynamic>) continue;
        final parsed = _parseFileEntry(rawFile);
        if (parsed != null) files.add(parsed);
      }
    }

    return ArchiveItemMetadata(
      identifier: resolvedId,
      title: title,
      creator: _asString(meta['creator']),
      album: _asString(meta['album']),
      year: _parseYear(meta['year'] ?? meta['date']),
      collections: _asStringList(meta['collection']),
      license: evaluateArchiveLicense(licenseUrl: licenseUrl, rights: rights),
      files: files,
      server: _asString(json['server']),
      dir: _asString(json['dir']),
      isDark: isDark,
      accessRestricted: accessRestricted,
    );
  }

  /// Selects the best original FLAC file from [item], or returns `null` if no
  /// eligible original FLAC exists. Never selects derived/transcoded FLACs or
  /// lossy formats.
  ArchiveFileEntry? selectOriginalFlac(
    ArchiveItemMetadata item, {
    String? preferredTitle,
  }) {
    if (!item.isAvailable || !item.license.isEligible) return null;

    final originals = item.files.where((f) {
      if (!f.isOriginalFlac) return false;
      if (!_isSafeArchiveFileName(f.name)) return false;
      if (f.sizeBytes == null || f.sizeBytes! <= 0) return false;
      return true;
    }).toList();

    if (originals.isEmpty) return null;
    if (originals.length == 1 || preferredTitle == null || preferredTitle.trim().isEmpty) {
      originals.sort((a, b) {
        final aHasHash = (a.md5 != null || a.sha1 != null) ? 1 : 0;
        final bHasHash = (b.md5 != null || b.sha1 != null) ? 1 : 0;
        return bHasHash.compareTo(aHasHash);
      });
      return originals.first;
    }

    final targetTokens = _normalizeWords(preferredTitle);
    originals.sort((a, b) {
      final aScore = _matchFileScore(a, targetTokens);
      final bScore = _matchFileScore(b, targetTokens);
      if (aScore != bScore) return bScore.compareTo(aScore);
      final aHasHash = (a.md5 != null || a.sha1 != null) ? 1 : 0;
      final bHasHash = (b.md5 != null || b.sha1 != null) ? 1 : 0;
      return bHasHash.compareTo(aHasHash);
    });
    return originals.first;
  }

  /// Downloads [fileUri] into [partialFile] with HTTP `Range` resume,
  /// `fLaC` magic-byte guard, cooperative [CancellationToken], and optional
  /// MD5/SHA-1 checksum verification.
  Future<({
    int downloadedBytes,
    int? expectedBytes,
    String? etag,
    String? lastModified,
  })> downloadFile({
    required Uri fileUri,
    required File partialFile,
    int resumeFromByte = 0,
    String? expectedMd5,
    String? expectedSha1,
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

    var effectiveOffset = resumeFromByte;
    if (effectiveOffset > 0 && !await partialFile.exists()) {
      effectiveOffset = 0;
    } else if (effectiveOffset > 0) {
      final actualLen = await partialFile.length();
      if (actualLen != effectiveOffset) {
        effectiveOffset = actualLen;
      }
    }

    final request = http.Request('GET', fileUri);
    if (effectiveOffset > 0) {
      request.headers[HttpHeaders.rangeHeader] = 'bytes=$effectiveOffset-';
      if (expectedEtag != null && expectedEtag.isNotEmpty) {
        request.headers[HttpHeaders.ifRangeHeader] = expectedEtag;
      } else if (expectedLastModified != null &&
          expectedLastModified.isNotEmpty) {
        request.headers[HttpHeaders.ifRangeHeader] = expectedLastModified;
      }
    }

    final http.StreamedResponse response;
    try {
      response = await _httpClient.send(request).timeout(_downloadTimeout);
    } on TimeoutException {
      throw const InternetArchiveException(
        'Internet Archive download timed out',
        isRetryable: true,
      );
    } on SocketException catch (e) {
      throw InternetArchiveException(
        'Network error downloading from Internet Archive: ${e.message}',
        isRetryable: true,
      );
    } on HttpException catch (e) {
      throw InternetArchiveException(
        'HTTP error downloading from Internet Archive: ${e.message}',
        isRetryable: true,
      );
    }

    final statusCode = response.statusCode;
    if (statusCode == 416) {
      // Drain and reset partial on invalid range if smaller than expected,
      // or complete if already at expectedTotalBytes.
      await response.stream.drain<void>();
      if (expectedTotalBytes != null &&
          effectiveOffset == expectedTotalBytes &&
          effectiveOffset > 0) {
        await _verifyChecksums(
          partialFile,
          expectedMd5: expectedMd5,
          expectedSha1: expectedSha1,
        );
        onProgress(1.0);
        return (
          downloadedBytes: effectiveOffset,
          expectedBytes: expectedTotalBytes,
          etag: expectedEtag,
          lastModified: expectedLastModified,
        );
      }
      throw const InternetArchiveException(
        'HTTP 416 Range Not Satisfiable from Internet Archive',
        statusCode: 416,
        isRetryable: false,
      );
    }
    if (statusCode == 429 || statusCode >= 500) {
      await response.stream.drain<void>();
      throw InternetArchiveException(
        'Internet Archive temporary error HTTP $statusCode',
        statusCode: statusCode,
        isRetryable: true,
      );
    }
    if (statusCode != 200 && statusCode != 206) {
      await response.stream.drain<void>();
      throw InternetArchiveException(
        'Internet Archive rejected download with HTTP $statusCode',
        statusCode: statusCode,
        isRetryable: false,
      );
    }

    final contentType =
        response.headers[HttpHeaders.contentTypeHeader]?.toLowerCase() ?? '';
    if (contentType.contains('text/html') ||
        contentType.contains('application/json') ||
        contentType.contains('audio/mpeg') ||
        contentType.contains('audio/mp4')) {
      await response.stream.drain<void>();
      throw InternetArchiveException(
        'Unexpected Content-Type "$contentType" when expecting FLAC',
        statusCode: statusCode,
        isRetryable: false,
      );
    }

    var startByte = effectiveOffset;
    if (statusCode == 200 && effectiveOffset > 0) {
      // Server ignored Range; restart from byte 0.
      startByte = 0;
    }

    final etag = response.headers[HttpHeaders.etagHeader];
    final lastModified = response.headers[HttpHeaders.lastModifiedHeader];
    final contentLength = response.contentLength;
    final totalBytes = _resolveTotalBytes(
      statusCode: statusCode,
      contentRange: response.headers[HttpHeaders.contentRangeHeader],
      contentLength: contentLength,
      startByte: startByte,
    );

    if (expectedTotalBytes != null &&
        totalBytes != null &&
        startByte > 0 &&
        totalBytes != expectedTotalBytes) {
      await response.stream.drain<void>();
      throw InternetArchiveException(
        'Remote file size changed ($expectedTotalBytes -> $totalBytes)',
        isRetryable: false,
      );
    }

    await partialFile.parent.create(recursive: true);
    final sink = partialFile.openWrite(
      mode: startByte > 0 ? FileMode.append : FileMode.write,
    );

    var received = startByte;
    final headerProbe = <int>[];
    var checkedMagic = startByte > 0;
    onTransferMetadata?.call(
      downloadedBytes: received,
      expectedBytes: totalBytes,
      etag: etag,
      lastModified: lastModified,
    );

    try {
      await for (final chunk in response.stream) {
        if (cancel.isCancelled) {
          throw const DownloadCancelledException();
        }
        if (!checkedMagic) {
          headerProbe.addAll(chunk);
          if (headerProbe.length >= 4) {
            if (headerProbe[0] != 0x66 ||
                headerProbe[1] != 0x4C ||
                headerProbe[2] != 0x61 ||
                headerProbe[3] != 0x43) {
              throw const InternetArchiveException(
                'Downloaded stream does not start with fLaC magic bytes',
                isRetryable: false,
              );
            }
            checkedMagic = true;
          }
        }
        sink.add(chunk);
        received += chunk.length;
        if (totalBytes != null && totalBytes > 0) {
          onProgress((received / totalBytes).clamp(0.0, 1.0));
        }
      }
      if (!checkedMagic) {
        throw const InternetArchiveException(
          'Downloaded stream too short for FLAC header',
          isRetryable: false,
        );
      }
      await sink.flush();
    } finally {
      await sink.close();
    }

    await _verifyChecksums(
      partialFile,
      expectedMd5: expectedMd5,
      expectedSha1: expectedSha1,
    );

    onTransferMetadata?.call(
      downloadedBytes: received,
      expectedBytes: totalBytes ?? received,
      etag: etag,
      lastModified: lastModified,
    );
    onProgress(1.0);
    return (
      downloadedBytes: received,
      expectedBytes: totalBytes ?? received,
      etag: etag,
      lastModified: lastModified,
    );
  }

  Future<void> _verifyChecksums(
    File file, {
    String? expectedMd5,
    String? expectedSha1,
  }) async {
    final cleanMd5 = expectedMd5?.trim().toLowerCase();
    if (cleanMd5 != null && cleanMd5.isNotEmpty) {
      final digest = await md5.bind(file.openRead()).first;
      if (digest.toString().toLowerCase() != cleanMd5) {
        throw InternetArchiveException(
          'Archive MD5 mismatch: expected $cleanMd5, got $digest',
          isRetryable: false,
        );
      }
    }
    final cleanSha1 = expectedSha1?.trim().toLowerCase();
    if (cleanSha1 != null && cleanSha1.isNotEmpty) {
      final digest = await sha1.bind(file.openRead()).first;
      if (digest.toString().toLowerCase() != cleanSha1) {
        throw InternetArchiveException(
          'Archive SHA-1 mismatch: expected $cleanSha1, got $digest',
          isRetryable: false,
        );
      }
    }
  }

  Future<Map<String, dynamic>> _getJson(Uri uri) async {
    final http.Response response;
    try {
      response = await _httpClient.get(uri).timeout(_requestTimeout);
    } on TimeoutException {
      throw const InternetArchiveException(
        'Internet Archive API request timed out',
        isRetryable: true,
      );
    } on SocketException catch (e) {
      throw InternetArchiveException(
        'Network error contacting Internet Archive: ${e.message}',
        isRetryable: true,
      );
    } on HttpException catch (e) {
      throw InternetArchiveException(
        'HTTP error contacting Internet Archive: ${e.message}',
        isRetryable: true,
      );
    }

    if (response.statusCode == 429 || response.statusCode >= 500) {
      throw InternetArchiveException(
        'Internet Archive API temporary error HTTP ${response.statusCode}',
        statusCode: response.statusCode,
        isRetryable: true,
      );
    }
    if (response.statusCode != 200) {
      throw InternetArchiveException(
        'Internet Archive API failed with HTTP ${response.statusCode}',
        statusCode: response.statusCode,
        isRetryable: false,
      );
    }

    final decoded = jsonDecode(response.body);
    if (decoded is! Map<String, dynamic>) {
      throw const InternetArchiveException('Expected JSON object from Archive API');
    }
    return decoded;
  }

  ArchiveFileEntry? _parseFileEntry(Map<String, dynamic> raw) {
    final name = _asString(raw['name']);
    if (name == null || name.isEmpty) return null;
    final source = (_asString(raw['source']) ?? '').trim().toLowerCase();
    final format = (_asString(raw['format']) ?? '').trim();
    final lowerFormat = format.toLowerCase();
    final lowerName = name.toLowerCase();
    final originalRef = _asString(raw['original']);

    final classification = _classifyFile(
      lowerName: lowerName,
      source: source,
      lowerFormat: lowerFormat,
      hasOriginalRef: originalRef != null && originalRef.isNotEmpty,
    );

    return ArchiveFileEntry(
      name: name,
      source: source,
      format: format,
      classification: classification,
      sizeBytes: _asInt(raw['size']),
      md5: _asString(raw['md5']),
      sha1: _asString(raw['sha1']),
      title: _asString(raw['title']),
      artist: _asString(raw['artist']),
      album: _asString(raw['album']),
      track: _asString(raw['track']),
      durationSeconds: _asDouble(raw['length']),
      originalSourceFile: originalRef,
    );
  }

  ArchiveFileClassification _classifyFile({
    required String lowerName,
    required String source,
    required String lowerFormat,
    required bool hasOriginalRef,
  }) {
    for (final ext in _metadataExtensions) {
      if (lowerName.endsWith(ext)) {
        return ArchiveFileClassification.metadataOrChecksum;
      }
    }
    if (lowerFormat.contains('metadata') ||
        lowerFormat.contains('checksum') ||
        lowerFormat.contains('fingerprint') ||
        lowerFormat.contains('xml') ||
        lowerFormat.contains('sqlite') ||
        lowerFormat.contains('torrent') ||
        lowerFormat.contains('jpeg') ||
        lowerFormat.contains('png')) {
      return ArchiveFileClassification.metadataOrChecksum;
    }

    final hasFlacExt = lowerName.endsWith('.flac');
    final hasFlacFormat = lowerFormat.contains('flac');
    final hasConflictingFormat =
        lowerFormat.contains('mp3') ||
        lowerFormat.contains('ogg') ||
        lowerFormat.contains('vorbis') ||
        lowerFormat.contains('aac') ||
        lowerFormat.contains('opus') ||
        lowerFormat.contains('wave') ||
        lowerFormat.contains('wav') ||
        lowerFormat.contains('aiff') ||
        lowerFormat.contains('alac') ||
        lowerFormat.contains('m4a');

    if (hasFlacExt && hasFlacFormat && !hasConflictingFormat) {
      if (source == 'original' && !hasOriginalRef) {
        return ArchiveFileClassification.originalFlac;
      }
      return ArchiveFileClassification.derivedFlac;
    }

    return ArchiveFileClassification.otherAudio;
  }

  int? _resolveTotalBytes({
    required int statusCode,
    required String? contentRange,
    required int? contentLength,
    required int startByte,
  }) {
    if (statusCode == 206 && contentRange != null) {
      final slash = contentRange.lastIndexOf('/');
      if (slash != -1) {
        final total = int.tryParse(contentRange.substring(slash + 1).trim());
        if (total != null && total > 0) return total;
      }
    }
    if (contentLength != null && contentLength > 0) {
      return startByte + contentLength;
    }
    return null;
  }

  int _matchFileScore(ArchiveFileEntry entry, Set<String> targetTokens) {
    final fileTokens = _normalizeWords(entry.title ?? entry.name);
    var overlap = 0;
    for (final t in targetTokens) {
      if (fileTokens.contains(t)) overlap++;
    }
    return overlap;
  }

  Set<String> _normalizeWords(String input) {
    return input
        .toLowerCase()
        .replaceAll(RegExp(r'[^a-z0-9\s]'), ' ')
        .split(RegExp(r'\s+'))
        .where((w) => w.length >= 2)
        .toSet();
  }

  String _escapeLucene(String input) {
    return input.replaceAll(RegExp(r'[+\-&|!(){}\[\]^"~*?:\\/]'), ' ').trim();
  }

  String? _asString(Object? value) {
    if (value is String) {
      final t = value.trim();
      return t.isEmpty ? null : t;
    }
    if (value is List && value.isNotEmpty && value.first is String) {
      final t = (value.first as String).trim();
      return t.isEmpty ? null : t;
    }
    return null;
  }

  List<String> _asStringList(Object? value) {
    if (value is String && value.trim().isNotEmpty) return [value.trim()];
    if (value is List) {
      return value
          .whereType<String>()
          .map((e) => e.trim())
          .where((e) => e.isNotEmpty)
          .toList();
    }
    return const [];
  }

  int? _asInt(Object? value) {
    if (value is int) return value;
    if (value is String) return int.tryParse(value.trim());
    return null;
  }

  double? _asDouble(Object? value) {
    if (value is num) return value.toDouble();
    if (value is String) return double.tryParse(value.trim());
    return null;
  }

  int? _parseYear(Object? value) {
    final s = _asString(value);
    if (s == null) return null;
    final match = RegExp(r'\b(1[0-9]{3}|20[0-9]{2})\b').firstMatch(s);
    if (match == null) return null;
    return int.tryParse(match.group(1)!);
  }

  bool _asBool(Object? value) {
    if (value is bool) return value;
    if (value is String) return value.trim().toLowerCase() == 'true';
    return false;
  }

  void close() {
    if (_ownsClient) _httpClient.close();
  }
}
