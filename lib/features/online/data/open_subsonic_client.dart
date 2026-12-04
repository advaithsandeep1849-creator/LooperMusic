import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:crypto/crypto.dart';
import 'package:http/http.dart' as http;
import 'package:looper_player/features/online/data/server_credentials_store.dart';
import 'package:looper_player/features/online/domain/audio_source_provider.dart';

/// Base exception for OpenSubsonic protocol, auth, HTTP, and format errors.
class OpenSubsonicException implements Exception {
  const OpenSubsonicException(
    this.message, {
    this.code,
    this.isPermanent = false,
  });

  final String message;
  final int? code;
  final bool isPermanent;

  @override
  String toString() => code == null ? message : '$message (code $code)';
}

class OpenSubsonicAuthException extends OpenSubsonicException {
  const OpenSubsonicAuthException(super.message, {super.code})
    : super(isPermanent: true);
}

class OpenSubsonicVersionException extends OpenSubsonicException {
  const OpenSubsonicVersionException(super.message) : super(isPermanent: true);
}

class OpenSubsonicNotFoundException extends OpenSubsonicException {
  const OpenSubsonicNotFoundException(super.message) : super(isPermanent: true);
}

class OpenSubsonicHttpException extends OpenSubsonicException {
  const OpenSubsonicHttpException(
    super.message, {
    super.code,
    super.isPermanent = false,
    this.retryAfter,
  });

  final Duration? retryAfter;

  /// Parses an HTTP `Retry-After` header (integer delay seconds or HTTP-date).
  static Duration? parseRetryAfter(String? raw, {DateTime? now}) {
    if (raw == null) return null;
    final trimmed = raw.trim();
    if (trimmed.isEmpty) return null;

    final seconds = int.tryParse(trimmed);
    if (seconds != null) {
      return seconds <= 0 ? Duration.zero : Duration(seconds: seconds);
    }

    try {
      final target = HttpDate.parse(trimmed);
      final diff = target.difference(now ?? DateTime.now().toUtc());
      return diff.isNegative ? Duration.zero : diff;
    } catch (_) {
      return null;
    }
  }
}

class OpenSubsonicProtocolException extends OpenSubsonicException {
  const OpenSubsonicProtocolException(super.message) : super(isPermanent: true);
}

class OpenSubsonicUnexpectedResponseException extends OpenSubsonicException {
  const OpenSubsonicUnexpectedResponseException(
    super.message, {
    super.isPermanent = true,
  });
}

class OpenSubsonicFormatException extends OpenSubsonicException {
  const OpenSubsonicFormatException(super.message) : super(isPermanent: true);
}

class OpenSubsonicStorageException extends OpenSubsonicException {
  const OpenSubsonicStorageException(super.message) : super(isPermanent: false);
}

/// Parsed HTTP `Content-Range` header (`bytes <start>-<end>/<total>` or
/// `bytes */<total>`).
class ContentRangeHeader {
  const ContentRangeHeader._({
    required this.isUnsatisfiable,
    this.start,
    this.end,
    this.total,
  });

  final bool isUnsatisfiable;
  final int? start;
  final int? end;
  final int? total;

  int? get rangeLength =>
      (start != null && end != null) ? (end! - start! + 1) : null;

  static final RegExp _rangePattern = RegExp(
    r'^bytes\s+(\d+)-(\d+)/(\d+|\*)$',
    caseSensitive: false,
  );
  static final RegExp _unsatisfiablePattern = RegExp(
    r'^bytes\s+\*/(\d+)$',
    caseSensitive: false,
  );

  static ContentRangeHeader? parse(String? raw) {
    if (raw == null) return null;
    final trimmed = raw.trim();
    if (trimmed.isEmpty) return null;

    final unsat = _unsatisfiablePattern.firstMatch(trimmed);
    if (unsat != null) {
      final total = int.tryParse(unsat.group(1)!);
      if (total == null || total < 0) return null;
      return ContentRangeHeader._(isUnsatisfiable: true, total: total);
    }

    final match = _rangePattern.firstMatch(trimmed);
    if (match == null) return null;
    final start = int.tryParse(match.group(1)!);
    final end = int.tryParse(match.group(2)!);
    final totalRaw = match.group(3)!;
    final total = totalRaw == '*' ? null : int.tryParse(totalRaw);
    if (start == null || end == null || start < 0 || end < start) return null;
    if (totalRaw != '*' && (total == null || total <= 0 || end >= total)) {
      return null;
    }
    return ContentRangeHeader._(
      isUnsatisfiable: false,
      start: start,
      end: end,
      total: total,
    );
  }
}

/// Capabilities returned by `/rest/ping.view`.
class OpenSubsonicServerInfo {
  const OpenSubsonicServerInfo({
    required this.apiVersion,
    required this.openSubsonic,
    this.serverType,
    this.serverVersion,
    this.extensions = const [],
  });

  final String apiVersion;
  final bool openSubsonic;
  final String? serverType;
  final String? serverVersion;
  final List<OpenSubsonicExtensionInfo> extensions;
}

/// Extension entry returned by `/rest/getOpenSubsonicExtensions.view`.
class OpenSubsonicExtensionInfo {
  const OpenSubsonicExtensionInfo({required this.name, required this.versions});

  final String name;
  final List<int> versions;
}

/// Track metadata parsed from OpenSubsonic `search3` / `getSong` responses.
class OpenSubsonicSong {
  const OpenSubsonicSong({
    required this.id,
    required this.title,
    this.artist,
    this.album,
    this.durationSeconds,
    this.track,
    this.discNumber,
    this.year,
    this.suffix,
    this.contentType,
    this.bitRate,
    this.size,
    this.coverArt,
    this.isrc,
    this.musicBrainzId,
    this.bitDepth,
    this.samplingRate,
  });

  final String id;
  final String title;
  final String? artist;
  final String? album;
  final int? durationSeconds;
  final int? track;
  final int? discNumber;
  final int? year;
  final String? suffix;
  final String? contentType;
  final int? bitRate;
  final int? size;
  final String? coverArt;
  final String? isrc;
  final String? musicBrainzId;
  final int? bitDepth;
  final int? samplingRate;

  int? get durationMs => durationSeconds == null || durationSeconds! <= 0
      ? null
      : durationSeconds! * 1000;

  factory OpenSubsonicSong.fromJson(Map<String, dynamic> json) {
    String? extractedIsrc;
    final rawIsrc = json['isrc'];
    if (rawIsrc is String && rawIsrc.trim().isNotEmpty) {
      extractedIsrc = rawIsrc.trim();
    } else if (rawIsrc is List && rawIsrc.isNotEmpty) {
      for (final item in rawIsrc) {
        if (item is String && item.trim().isNotEmpty) {
          extractedIsrc = item.trim();
          break;
        }
      }
    }

    return OpenSubsonicSong(
      id: json['id']?.toString() ?? '',
      title: json['title']?.toString() ?? '',
      artist: json['artist'] as String?,
      album: json['album'] as String?,
      durationSeconds: _asInt(json['duration']),
      track: _asInt(json['track']),
      discNumber: _asInt(json['discNumber']),
      year: _asInt(json['year']),
      suffix: (json['suffix'] as String?)?.toLowerCase(),
      contentType: json['contentType'] as String?,
      bitRate: _asInt(json['bitRate']),
      size: _asInt(json['size']),
      coverArt: json['coverArt']?.toString(),
      isrc: extractedIsrc,
      musicBrainzId: json['musicBrainzId'] as String?,
      bitDepth: _asInt(json['bitDepth']),
      samplingRate: _asInt(json['samplingRate'] ?? json['sampleRate']),
    );
  }

  static int? _asInt(Object? value) {
    if (value is int) return value;
    if (value is num) return value.toInt();
    if (value is String) return int.tryParse(value);
    return null;
  }
}

/// Outcome of streaming a track from `/rest/stream.view`.
class OpenSubsonicStreamResult {
  const OpenSubsonicStreamResult({
    required this.partialFile,
    required this.bytesReceived,
    required this.hasFlacSignature,
    required this.detectedFormat,
    required this.responseContentType,
    required this.acceptsByteRanges,
    this.totalBytesOnDisk,
    this.expectedTotalBytes,
    this.etag,
    this.lastModified,
    this.restartedFromZero = false,
  });

  final File partialFile;
  final int bytesReceived;
  final bool hasFlacSignature;
  final AudioFormat? detectedFormat;
  final String? responseContentType;
  final bool acceptsByteRanges;
  final int? totalBytesOnDisk;
  final int? expectedTotalBytes;
  final String? etag;
  final String? lastModified;
  final bool restartedFromZero;
}

/// Pure OpenSubsonic / Navidrome HTTP protocol client with token auth,
/// credential redaction, and streaming original-format checks.
class OpenSubsonicClient {
  OpenSubsonicClient({
    required this.config,
    required this.credentials,
    http.Client? httpClient,
    Random? random,
    this.requestTimeout = const Duration(seconds: 20),
  }) : _http = httpClient ?? http.Client(),
       _ownsHttpClient = httpClient == null,
       _random = random ?? Random.secure();

  static const String apiVersion = '1.16.1';
  static const String clientName = 'Looper';
  static const String minSupportedApiVersion = '1.13.0';

  final OpenSubsonicServerConfig config;
  final OpenSubsonicCredentials credentials;
  final http.Client _http;
  final bool _ownsHttpClient;
  final Random _random;
  final Duration requestTimeout;

  /// Closes the underlying [http.Client] if owned by this instance.
  void close() {
    if (_ownsHttpClient) {
      _http.close();
    }
  }

  /// Generates a cryptographically random 16-character hex salt.
  static String generateSalt([Random? random]) {
    final rng = random ?? Random.secure();
    final bytes = List<int>.generate(8, (_) => rng.nextInt(256));
    return bytes.map((b) => b.toRadixString(16).padLeft(2, '0')).join();
  }

  /// Computes Subsonic token `t = md5(password + salt)`.
  static String computeToken(String password, String salt) {
    return md5.convert(utf8.encode('$password$salt')).toString();
  }

  /// Strips sensitive auth query parameters before logging or formatting errors.
  static Uri redactUri(Uri uri) {
    final redacted = Map<String, String>.from(uri.queryParameters);
    for (final key in const ['t', 's', 'p', 'apiKey', 'u']) {
      if (redacted.containsKey(key)) {
        redacted[key] = '***';
      }
    }
    return uri.replace(queryParameters: redacted);
  }

  Map<String, String> buildAuthParams() {
    final base = <String, String>{
      'v': apiVersion,
      'c': clientName,
      'f': 'json',
    };
    final apiKey = credentials.apiKey;
    if (apiKey != null && apiKey.isNotEmpty) {
      base['apiKey'] = apiKey;
      return base;
    }
    final password = credentials.password ?? '';
    final salt = generateSalt(_random);
    base['u'] = credentials.username;
    base['t'] = computeToken(password, salt);
    base['s'] = salt;
    return base;
  }

  Uri buildRestUri(
    String endpoint, [
    Map<String, String> extraParams = const {},
  ]) {
    final normalizedBase = ServerCredentialsStore.validateAndNormalizeUrl(
      config.baseUrl,
      allowInsecureHttp: config.allowInsecureHttp,
    );
    final baseUri = Uri.parse(normalizedBase);
    final params = <String, String>{...buildAuthParams(), ...extraParams};
    return baseUri.replace(
      path: '${baseUri.path}/rest/$endpoint',
      queryParameters: params,
    );
  }

  /// Builds `/rest/stream.view` URI using `format=raw` to request the original
  /// un-transcoded audio file (avoiding `/rest/download.view` and Navidrome's
  /// `ND_AUTOTRANSCODEDOWNLOAD` behavior).
  Uri buildStreamUri(String songId, {bool raw = true}) {
    return buildRestUri('stream.view', {
      'id': songId,
      if (raw) 'format': 'raw',
    });
  }

  Future<OpenSubsonicServerInfo> ping() async {
    final payload = await _getJson('ping.view');
    final version = payload['version'] as String? ?? '0.0.0';
    if (!_isVersionSupported(version, minSupportedApiVersion)) {
      throw OpenSubsonicVersionException(
        'Server API version $version is below minimum $minSupportedApiVersion',
      );
    }
    final openSubsonic = payload['openSubsonic'] == true;
    final extensions = openSubsonic
        ? await getOpenSubsonicExtensions()
        : const <OpenSubsonicExtensionInfo>[];
    return OpenSubsonicServerInfo(
      apiVersion: version,
      openSubsonic: openSubsonic,
      serverType: payload['type'] as String?,
      serverVersion: payload['serverVersion'] as String?,
      extensions: extensions,
    );
  }

  Future<List<OpenSubsonicExtensionInfo>> getOpenSubsonicExtensions() async {
    try {
      final payload = await _getJson('getOpenSubsonicExtensions.view');
      final raw = payload['openSubsonicExtensions'];
      if (raw is! List) return const [];
      final result = <OpenSubsonicExtensionInfo>[];
      for (final item in raw) {
        if (item is Map) {
          final name = item['name']?.toString() ?? '';
          final rawVersions = item['versions'];
          final versions = <int>[
            if (rawVersions is List)
              for (final v in rawVersions)
                if (v is int) v else if (v is num) v.toInt(),
          ];
          if (name.isNotEmpty) {
            result.add(
              OpenSubsonicExtensionInfo(name: name, versions: versions),
            );
          }
        }
      }
      return result;
    } on OpenSubsonicAuthException {
      rethrow;
    } on OpenSubsonicException {
      return const [];
    }
  }

  Future<List<OpenSubsonicSong>> search3(
    String query, {
    int songCount = 25,
    int songOffset = 0,
  }) async {
    final payload = await _getJson('search3.view', {
      'query': query,
      'artistCount': '0',
      'albumCount': '0',
      'songCount': '$songCount',
      'songOffset': '$songOffset',
    });
    final searchResult = payload['searchResult3'];
    if (searchResult is! Map) return const [];
    final rawSongs = searchResult['song'];
    if (rawSongs is! List) return const [];
    return [
      for (final item in rawSongs)
        if (item is Map)
          OpenSubsonicSong.fromJson(Map<String, dynamic>.from(item)),
    ];
  }

  Future<OpenSubsonicSong?> getSong(String songId) async {
    final payload = await _getJson('getSong.view', {'id': songId});
    final rawSong = payload['song'];
    if (rawSong is! Map) return null;
    return OpenSubsonicSong.fromJson(Map<String, dynamic>.from(rawSong));
  }

  /// Streams `/rest/stream.view?format=raw` directly to [partialFile] without
  /// buffering the full file in memory, supporting HTTP `Range` / `If-Range`
  /// resume, `Content-Range` & `Content-Length` consistency validation,
  /// `200`/`206`/`416` handling, ETag/Last-Modified representation checks, and
  /// prompt cancellation.
  Future<OpenSubsonicStreamResult> streamTrack(
    String songId,
    File partialFile, {
    required bool requireFlac,
    int resumeFromByte = 0,
    String? expectedEtag,
    String? expectedLastModified,
    int? expectedTotalBytes,
    void Function(int received, int? total)? onProgress,
    void Function({
      int? downloadedBytes,
      int? expectedBytes,
      String? etag,
      String? lastModified,
    })?
    onTransferMetadata,
    CancellationToken? cancel,
    bool allow416Restart = true,
    bool preservePartialOnCancel = false,
  }) async {
    if (cancel?.isCancelled == true) {
      throw const DownloadCancelledException();
    }

    var effectiveResumeFromByte = resumeFromByte;
    if (effectiveResumeFromByte > 0) {
      if (!await partialFile.exists()) {
        effectiveResumeFromByte = 0;
      } else {
        final actualLen = await partialFile.length();
        if (actualLen < effectiveResumeFromByte) {
          effectiveResumeFromByte = actualLen;
        }
      }
    }

    final uri = buildStreamUri(songId, raw: true);
    final request = http.Request('GET', uri);
    if (effectiveResumeFromByte > 0) {
      request.headers['Range'] = 'bytes=$effectiveResumeFromByte-';
      final cleanEtag = expectedEtag?.trim();
      final cleanLastMod = expectedLastModified?.trim();
      if (cleanEtag != null &&
          cleanEtag.isNotEmpty &&
          !cleanEtag.startsWith('W/')) {
        request.headers['If-Range'] = cleanEtag;
      } else if (cleanLastMod != null && cleanLastMod.isNotEmpty) {
        request.headers['If-Range'] = cleanLastMod;
      }
    }

    final http.StreamedResponse response;
    try {
      response = await _http.send(request).timeout(requestTimeout);
    } on TimeoutException {
      throw const OpenSubsonicHttpException(
        'Connection timed out while streaming',
        isPermanent: false,
      );
    } on SocketException catch (e) {
      throw OpenSubsonicHttpException(
        'Network error: ${e.message}',
        isPermanent: false,
      );
    } on http.ClientException catch (e) {
      final safeMsg = e.message.replaceAll(
        uri.toString(),
        redactUri(uri).toString(),
      );
      throw OpenSubsonicHttpException(
        'HTTP client error: $safeMsg',
        isPermanent: false,
      );
    }

    final status = response.statusCode;
    final responseEtag = response.headers['etag']?.trim();
    final responseLastModified = response.headers['last-modified']?.trim();

    if (status == 401 || status == 403) {
      await _drainQuietly(response.stream);
      throw OpenSubsonicAuthException(
        'Server rejected credentials (HTTP $status)',
        code: status,
      );
    }
    if (status == 404 || status == 410) {
      await _drainQuietly(response.stream);
      throw OpenSubsonicNotFoundException(
        'Track not found on server (HTTP $status)',
      );
    }

    if (status == 416) {
      await _drainQuietly(response.stream);
      final unsatRange = ContentRangeHeader.parse(
        response.headers['content-range'],
      );
      final existingBytes = await partialFile.exists()
          ? await partialFile.length()
          : 0;
      final etagOk =
          expectedEtag == null ||
          expectedEtag.trim().isEmpty ||
          (responseEtag != null && responseEtag == expectedEtag.trim());
      final lastModOk =
          (expectedEtag != null && expectedEtag.trim().isNotEmpty) ||
          expectedLastModified == null ||
          expectedLastModified.trim().isEmpty ||
          (responseLastModified != null &&
              responseLastModified == expectedLastModified.trim());
      if (unsatRange != null &&
          unsatRange.isUnsatisfiable &&
          unsatRange.total != null &&
          unsatRange.total == existingBytes &&
          existingBytes > 0 &&
          etagOk &&
          lastModOk &&
          (expectedTotalBytes == null || expectedTotalBytes == existingBytes)) {
        final headerProbe = await _readFilePrefix(partialFile, 4);
        final hasFlac = hasFlacMagicBytes(headerProbe);
        if (!requireFlac || hasFlac) {
          onTransferMetadata?.call(
            downloadedBytes: existingBytes,
            expectedBytes: unsatRange.total,
            etag: responseEtag ?? expectedEtag,
            lastModified: responseLastModified ?? expectedLastModified,
          );
          return OpenSubsonicStreamResult(
            partialFile: partialFile,
            bytesReceived: 0,
            hasFlacSignature: hasFlac,
            detectedFormat: requireFlac ? AudioFormat.flac : null,
            responseContentType: response.headers['content-type']
                ?.split(';')
                .first
                .trim()
                .toLowerCase(),
            acceptsByteRanges: true,
            totalBytesOnDisk: existingBytes,
            expectedTotalBytes: unsatRange.total,
            etag: responseEtag ?? expectedEtag,
            lastModified: responseLastModified ?? expectedLastModified,
          );
        }
      }

      if (allow416Restart) {
        if (await partialFile.exists()) {
          try {
            await partialFile.delete();
          } catch (_) {}
        }
        return streamTrack(
          songId,
          partialFile,
          requireFlac: requireFlac,
          resumeFromByte: 0,
          onProgress: onProgress,
          onTransferMetadata: onTransferMetadata,
          cancel: cancel,
          allow416Restart: false,
          preservePartialOnCancel: preservePartialOnCancel,
        );
      }
      throw const OpenSubsonicHttpException(
        'HTTP 416 Range Not Satisfiable could not be resolved',
        code: 416,
        isPermanent: false,
      );
    }

    if (status != 200 && status != 206) {
      await _drainQuietly(response.stream);
      final recoverable = status == 408 || status == 429 || status >= 500;
      final retryAfter = recoverable
          ? OpenSubsonicHttpException.parseRetryAfter(
              response.headers['retry-after'],
            )
          : null;
      throw OpenSubsonicHttpException(
        'Unexpected HTTP status $status from ${redactUri(uri).path}',
        code: status,
        isPermanent: !recoverable,
        retryAfter: retryAfter,
      );
    }

    final contentType = response.headers['content-type']
        ?.split(';')
        .first
        .trim()
        .toLowerCase();
    if (_isNonAudioErrorContentType(contentType)) {
      await _drainQuietly(response.stream);
      throw OpenSubsonicUnexpectedResponseException(
        'Expected audio stream, received $contentType',
      );
    }
    if (requireFlac && _isLossyContentType(contentType)) {
      await _drainQuietly(response.stream);
      throw OpenSubsonicFormatException(
        'Server returned lossy Content-Type "$contentType" instead of FLAC',
      );
    }

    ContentRangeHeader? parsedRange;
    var restartingFromZero = false;
    int? expectedFullTotalBytes;
    int? expectedStreamLength =
        (response.contentLength != null && response.contentLength! >= 0)
        ? response.contentLength
        : null;

    if (status == 206) {
      if (effectiveResumeFromByte <= 0) {
        await _drainQuietly(response.stream);
        throw const OpenSubsonicUnexpectedResponseException(
          'Server returned HTTP 206 Partial Content without a Range request',
        );
      }
      parsedRange = ContentRangeHeader.parse(response.headers['content-range']);
      if (parsedRange == null ||
          parsedRange.isUnsatisfiable ||
          parsedRange.start != effectiveResumeFromByte) {
        await _drainQuietly(response.stream);
        throw OpenSubsonicUnexpectedResponseException(
          'Invalid or mismatched Content-Range "${response.headers['content-range']}" for offset $effectiveResumeFromByte',
        );
      }
      final rangeLen = parsedRange.rangeLength!;
      if (expectedStreamLength != null && expectedStreamLength != rangeLen) {
        await _drainQuietly(response.stream);
        throw OpenSubsonicUnexpectedResponseException(
          'Inconsistent Content-Length ($expectedStreamLength) and Content-Range length ($rangeLen)',
        );
      }
      expectedStreamLength ??= rangeLen;
      expectedFullTotalBytes = parsedRange.total;

      if (expectedTotalBytes != null &&
          expectedFullTotalBytes != null &&
          expectedTotalBytes != expectedFullTotalBytes) {
        await _drainQuietly(response.stream);
        throw OpenSubsonicHttpException(
          'Representation total size changed ($expectedTotalBytes -> $expectedFullTotalBytes); refusing to append',
          code: 206,
          isPermanent: false,
        );
      }
      if (expectedEtag != null &&
          expectedEtag.trim().isNotEmpty &&
          (responseEtag == null ||
              responseEtag.isEmpty ||
              expectedEtag.trim() != responseEtag)) {
        await _drainQuietly(response.stream);
        throw const OpenSubsonicHttpException(
          'Server ETag missing or changed during 206 resume; refusing to append',
          code: 206,
          isPermanent: false,
        );
      }
      if ((expectedEtag == null || expectedEtag.trim().isEmpty) &&
          expectedLastModified != null &&
          expectedLastModified.trim().isNotEmpty &&
          (responseLastModified == null ||
              responseLastModified.isEmpty ||
              expectedLastModified.trim() != responseLastModified)) {
        await _drainQuietly(response.stream);
        throw const OpenSubsonicHttpException(
          'Server Last-Modified missing or changed during 206 resume; refusing to append',
          code: 206,
          isPermanent: false,
        );
      }
    } else {
      // status == 200 OK
      if (effectiveResumeFromByte > 0) {
        // Server ignored Range or If-Range failed: restart cleanly from byte 0
        // instead of appending a full 200 response onto the partial file.
        restartingFromZero = true;
        effectiveResumeFromByte = 0;
      }
      expectedFullTotalBytes = expectedStreamLength;
    }

    final acceptRanges =
        response.headers['accept-ranges']?.toLowerCase().contains('bytes') ==
            true ||
        status == 206;

    onTransferMetadata?.call(
      downloadedBytes: effectiveResumeFromByte,
      expectedBytes: expectedFullTotalBytes,
      etag: responseEtag ?? (status == 206 ? expectedEtag : null),
      lastModified:
          responseLastModified ?? (status == 206 ? expectedLastModified : null),
    );

    final writeMode = (status == 206 && effectiveResumeFromByte > 0)
        ? FileMode.append
        : FileMode.write;

    IOSink sink;
    try {
      await partialFile.parent.create(recursive: true);
      sink = partialFile.openWrite(mode: writeMode);
    } on FileSystemException catch (e) {
      await _drainQuietly(response.stream);
      throw OpenSubsonicStorageException(
        'Insufficient storage or file error opening partial file: ${e.message}',
      );
    }

    final headerBytes = <int>[];
    var totalReceived = 0;
    final baseOffset = effectiveResumeFromByte;

    try {
      await _consumeStreamWithCancellation(
        response.stream,
        cancel: cancel,
        onChunk: (chunk) {
          if (chunk.isEmpty) return;
          if (baseOffset == 0 && headerBytes.length < 64) {
            final needed = 64 - headerBytes.length;
            headerBytes.addAll(chunk.take(needed));
            if (headerBytes.length >= 4 &&
                !_looksLikeValidAudioHeader(headerBytes)) {
              throw const OpenSubsonicUnexpectedResponseException(
                'Server returned HTML or JSON payload instead of audio bytes',
              );
            }
            if (requireFlac &&
                headerBytes.length >= 4 &&
                !hasFlacMagicBytes(headerBytes)) {
              throw const OpenSubsonicFormatException(
                'Stream does not start with fLaC magic bytes',
              );
            }
          }
          if (expectedStreamLength != null &&
              totalReceived + chunk.length > expectedStreamLength) {
            throw OpenSubsonicHttpException(
              'Oversized HTTP response exceeded declared length ($expectedStreamLength bytes)',
              code: status,
              isPermanent: false,
            );
          }
          sink.add(chunk);
          totalReceived += chunk.length;
          onProgress?.call(
            baseOffset + totalReceived,
            expectedFullTotalBytes ??
                (expectedStreamLength != null
                    ? baseOffset + expectedStreamLength
                    : null),
          );
        },
      );
      await sink.flush();
    } on FileSystemException catch (e) {
      await sink.close();
      if (baseOffset == 0 && await partialFile.exists()) {
        try {
          await partialFile.delete();
        } catch (_) {}
      }
      throw OpenSubsonicStorageException(
        'Insufficient storage or file write error: ${e.message}',
      );
    } catch (e) {
      await sink.close();
      final keepPartialForResume =
          totalReceived > 0 &&
          ((preservePartialOnCancel && e is DownloadCancelledException) ||
              (cancel?.isCancelled != true &&
                  (e is SocketException ||
                      e is TimeoutException ||
                      e is http.ClientException ||
                      (e is OpenSubsonicHttpException && !e.isPermanent))));
      if (baseOffset == 0 &&
          !keepPartialForResume &&
          await partialFile.exists()) {
        try {
          await partialFile.delete();
        } catch (_) {}
      }
      rethrow;
    } finally {
      await sink.close();
    }

    if (totalReceived == 0) {
      if (baseOffset == 0 && await partialFile.exists()) {
        try {
          await partialFile.delete();
        } catch (_) {}
      }
      throw const OpenSubsonicUnexpectedResponseException(
        'Server returned an empty audio response',
      );
    }

    if (expectedStreamLength != null && totalReceived != expectedStreamLength) {
      throw OpenSubsonicHttpException(
        'Truncated HTTP response: received $totalReceived of $expectedStreamLength bytes',
        code: status,
        isPermanent: false,
      );
    }

    final prefixBytes = baseOffset == 0
        ? headerBytes
        : await _readFilePrefix(partialFile, 64);

    if (!_looksLikeValidAudioHeader(prefixBytes)) {
      if (baseOffset == 0 && await partialFile.exists()) {
        try {
          await partialFile.delete();
        } catch (_) {}
      }
      throw const OpenSubsonicUnexpectedResponseException(
        'Server returned HTML or JSON payload instead of audio bytes',
      );
    }

    final isFlac = hasFlacMagicBytes(prefixBytes);
    if (requireFlac && !isFlac) {
      if (baseOffset == 0 && await partialFile.exists()) {
        try {
          await partialFile.delete();
        } catch (_) {}
      }
      throw const OpenSubsonicFormatException(
        'Stream does not start with fLaC magic bytes',
      );
    }

    final totalOnDisk = baseOffset + totalReceived;

    return OpenSubsonicStreamResult(
      partialFile: partialFile,
      bytesReceived: totalReceived,
      hasFlacSignature: isFlac,
      detectedFormat: _inferAudioFormat(
        isFlac: isFlac,
        contentType: contentType,
      ),
      responseContentType: contentType,
      acceptsByteRanges: acceptRanges,
      totalBytesOnDisk: totalOnDisk,
      expectedTotalBytes: expectedFullTotalBytes ?? totalOnDisk,
      etag: responseEtag ?? (status == 206 ? expectedEtag : null),
      lastModified:
          responseLastModified ?? (status == 206 ? expectedLastModified : null),
      restartedFromZero: restartingFromZero,
    );
  }

  static Future<void> _drainQuietly(Stream<List<int>> stream) async {
    try {
      await stream.drain<void>();
    } catch (_) {}
  }

  static Future<List<int>> _readFilePrefix(File file, int maxBytes) async {
    if (!await file.exists()) return const [];
    final raf = await file.open(mode: FileMode.read);
    try {
      final len = await raf.length();
      final count = len < maxBytes ? len : maxBytes;
      if (count <= 0) return const [];
      return await raf.read(count);
    } finally {
      await raf.close();
    }
  }

  Future<void> _consumeStreamWithCancellation(
    Stream<List<int>> stream, {
    required void Function(List<int> chunk) onChunk,
    CancellationToken? cancel,
  }) async {
    final completer = Completer<void>();
    late final StreamSubscription<List<int>> sub;
    Timer? cancelTimer;
    var finished = false;

    Future<void> abortCancelled() async {
      if (finished) return;
      finished = true;
      cancelTimer?.cancel();
      try {
        await sub.cancel();
      } catch (_) {}
      if (!completer.isCompleted) {
        completer.completeError(const DownloadCancelledException());
      }
    }

    sub = stream.listen(
      (chunk) {
        if (finished) return;
        if (cancel?.isCancelled == true) {
          unawaited(abortCancelled());
          return;
        }
        try {
          onChunk(chunk);
        } catch (e, s) {
          finished = true;
          cancelTimer?.cancel();
          unawaited(sub.cancel());
          if (!completer.isCompleted) {
            completer.completeError(e, s);
          }
        }
      },
      onError: (Object e, StackTrace s) {
        if (finished) return;
        finished = true;
        cancelTimer?.cancel();
        if (!completer.isCompleted) {
          completer.completeError(e, s);
        }
      },
      onDone: () {
        if (finished) return;
        finished = true;
        cancelTimer?.cancel();
        if (!completer.isCompleted) {
          completer.complete();
        }
      },
      cancelOnError: true,
    );

    if (cancel != null) {
      cancelTimer = Timer.periodic(const Duration(milliseconds: 25), (_) {
        if (cancel.isCancelled && !finished) {
          unawaited(abortCancelled());
        }
      });
    }

    return completer.future;
  }

  /// Checks whether [bytes] starts with the 4-byte FLAC signature `fLaC`.
  static bool hasFlacMagicBytes(List<int> bytes) {
    return bytes.length >= 4 &&
        bytes[0] == 0x66 &&
        bytes[1] == 0x4C &&
        bytes[2] == 0x61 &&
        bytes[3] == 0x43;
  }

  Future<Map<String, dynamic>> _getJson(
    String endpoint, [
    Map<String, String> params = const {},
  ]) async {
    final uri = buildRestUri(endpoint, params);
    final http.Response response;
    try {
      response = await _http.get(uri).timeout(requestTimeout);
    } on TimeoutException {
      throw OpenSubsonicHttpException('Request timed out for /rest/$endpoint');
    } on SocketException catch (e) {
      throw OpenSubsonicHttpException('Network error: ${e.message}');
    } on http.ClientException catch (e) {
      final safeMsg = e.message.replaceAll(
        uri.toString(),
        redactUri(uri).toString(),
      );
      throw OpenSubsonicHttpException(
        'HTTP client error for /rest/$endpoint: $safeMsg',
      );
    }

    if (response.statusCode == 401 || response.statusCode == 403) {
      throw OpenSubsonicAuthException(
        'Authentication failed (HTTP ${response.statusCode})',
        code: response.statusCode,
      );
    }
    if (response.statusCode == 404) {
      throw OpenSubsonicNotFoundException(
        'Endpoint /rest/$endpoint not found (HTTP 404)',
      );
    }
    if (response.statusCode < 200 || response.statusCode >= 300) {
      throw OpenSubsonicHttpException(
        'HTTP ${response.statusCode} from /rest/$endpoint',
        code: response.statusCode,
      );
    }

    final Object? decoded;
    try {
      decoded = jsonDecode(response.body);
    } on FormatException {
      throw OpenSubsonicProtocolException(
        'Malformed JSON response from /rest/$endpoint',
      );
    }
    if (decoded is! Map) {
      throw OpenSubsonicProtocolException(
        'Unexpected JSON structure from /rest/$endpoint',
      );
    }
    final root = decoded['subsonic-response'];
    if (root is! Map) {
      throw OpenSubsonicProtocolException(
        'Missing subsonic-response envelope from /rest/$endpoint',
      );
    }
    final payload = Map<String, dynamic>.from(root);
    final status = payload['status']?.toString();
    if (status != 'ok') {
      final err = payload['error'];
      final code = err is Map ? (err['code'] as num?)?.toInt() : null;
      final message = err is Map
          ? (err['message']?.toString() ?? 'OpenSubsonic API error')
          : 'OpenSubsonic API error';
      if (code == 40 || code == 41 || code == 42 || code == 43 || code == 44) {
        throw OpenSubsonicAuthException(message, code: code);
      }
      throw OpenSubsonicException(message, code: code);
    }
    return payload;
  }

  static bool _isVersionSupported(String actual, String minimum) {
    final aParts = actual.split('.').map(int.tryParse).toList();
    final mParts = minimum.split('.').map(int.tryParse).toList();
    if (aParts.any((e) => e == null)) return false;
    final len = max(aParts.length, mParts.length);
    for (var i = 0; i < len; i++) {
      final a = i < aParts.length ? (aParts[i] ?? 0) : 0;
      final m = i < mParts.length ? (mParts[i] ?? 0) : 0;
      if (a > m) return true;
      if (a < m) return false;
    }
    return true;
  }

  static bool _isNonAudioErrorContentType(String? contentType) {
    if (contentType == null || contentType.isEmpty) return false;
    return contentType.startsWith('text/html') ||
        contentType.startsWith('application/json') ||
        contentType.startsWith('text/plain') ||
        contentType.startsWith('application/xml') ||
        contentType.startsWith('text/xml');
  }

  static bool _isLossyContentType(String? contentType) {
    if (contentType == null || contentType.isEmpty) return false;
    return contentType == 'audio/mpeg' ||
        contentType == 'audio/mp3' ||
        contentType == 'audio/mp4' ||
        contentType == 'audio/aac' ||
        contentType == 'audio/ogg' ||
        contentType == 'audio/webm' ||
        contentType == 'audio/opus';
  }

  static bool _looksLikeValidAudioHeader(List<int> headerBytes) {
    final ascii = utf8
        .decode(headerBytes, allowMalformed: true)
        .trimLeft()
        .toLowerCase();
    if (ascii.startsWith('<!doctype') ||
        ascii.startsWith('<html') ||
        ascii.startsWith('<?xml') ||
        ascii.startsWith('{')) {
      return false;
    }
    return true;
  }

  static AudioFormat? _inferAudioFormat({
    required bool isFlac,
    required String? contentType,
  }) {
    if (isFlac) return AudioFormat.flac;
    switch (contentType) {
      case 'audio/mpeg':
      case 'audio/mp3':
        return AudioFormat.mp3;
      case 'audio/mp4':
      case 'audio/aac':
        return AudioFormat.aac;
      case 'audio/ogg':
      case 'audio/opus':
      case 'audio/webm':
        return AudioFormat.opus;
      case 'audio/wav':
      case 'audio/x-wav':
        return AudioFormat.wav;
      case 'audio/flac':
      case 'audio/x-flac':
        // Do not report FLAC without fLaC magic bytes.
        return null;
      default:
        return null;
    }
  }
}
