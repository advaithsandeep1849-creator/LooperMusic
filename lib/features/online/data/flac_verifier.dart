import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:isolate';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:looper_player/features/online/domain/audio_source_provider.dart';

/// Outcome of Stage A–C FLAC verification.
enum FlacVerificationStatus {
  verified('verified'),
  invalidContainer('invalid_container'),
  invalidStreamInfo('invalid_streaminfo'),
  frameIntegrityFailed('frame_integrity_failed'),
  truncated('truncated'),
  unsupported('unsupported'),
  cancelled('cancelled'),
  verificationError('verification_error');

  const FlacVerificationStatus(this.storageValue);

  final String storageValue;

  bool get isVerified => this == FlacVerificationStatus.verified;

  bool get isConfirmedInvalid =>
      this == FlacVerificationStatus.invalidContainer ||
      this == FlacVerificationStatus.invalidStreamInfo ||
      this == FlacVerificationStatus.frameIntegrityFailed ||
      this == FlacVerificationStatus.truncated;
}

/// Distinct verification status for STREAMINFO PCM MD5 checksums.
enum PcmMd5Status {
  verified('verified'),
  mismatched('mismatched'),
  unavailable('unavailable'),
  notComputed('not_computed');

  const PcmMd5Status(this.storageValue);

  final String storageValue;
}

/// Parsed FLAC STREAMINFO metadata block.
class FlacStreamInfo {
  const FlacStreamInfo({
    required this.minBlockSize,
    required this.maxBlockSize,
    required this.minFrameSize,
    required this.maxFrameSize,
    required this.sampleRate,
    required this.channels,
    required this.bitDepth,
    required this.totalSamples,
    required this.md5,
  });

  final int minBlockSize;
  final int maxBlockSize;
  final int minFrameSize;
  final int maxFrameSize;
  final int sampleRate;
  final int channels;
  final int bitDepth;
  final int totalSamples;
  final Uint8List md5;

  bool get hasNonZeroMd5 => md5.any((b) => b != 0);

  Duration? get duration => sampleRate > 0 && totalSamples > 0
      ? Duration(microseconds: ((totalSamples * 1000000) / sampleRate).round())
      : null;
}

/// Structured result returned by [FlacVerifier].
class FlacVerificationResult {
  const FlacVerificationResult({
    required this.isContainerValid,
    required this.isStreamInfoValid,
    required this.isFrameIntegrityValid,
    required this.verificationStatus,
    required this.verificationMethod,
    this.sampleRate,
    this.bitDepth,
    this.channels,
    this.totalSamples,
    this.duration,
    this.failureReason,
    this.framesVerified = 0,
    this.crc8Verified = false,
    this.crc16Verified = false,
    this.pcmMd5Status = PcmMd5Status.notComputed,
  });

  final bool isContainerValid;
  final bool isStreamInfoValid;
  final bool isFrameIntegrityValid;
  final int? sampleRate;
  final int? bitDepth;
  final int? channels;
  final int? totalSamples;
  final Duration? duration;
  final FlacVerificationStatus verificationStatus;
  final String? failureReason;
  final String verificationMethod;
  final int framesVerified;
  final bool crc8Verified;
  final bool crc16Verified;
  final PcmMd5Status pcmMd5Status;
}

/// Exception thrown when a downloaded FLAC fails container or frame checks.
class FlacIntegrityException implements Exception {
  const FlacIntegrityException(this.result);

  final FlacVerificationResult result;

  @override
  String toString() =>
      'FLAC verification failed (${result.verificationStatus.storageValue}): '
      '${result.failureReason ?? 'unknown error'}';
}

/// Pluggable Stage B frame-verification backend.
abstract interface class FlacFrameVerifierBackend {
  String get methodName;

  Future<FlacFrameDecodeSummary> verifyFrames({
    required String filePath,
    required RandomAccessFile raf,
    required int audioStartOffset,
    required int fileLength,
    required FlacStreamInfo streamInfo,
    void Function(double progress)? onProgress,
    CancellationToken? cancel,
  });
}

class FlacFrameDecodeSummary {
  const FlacFrameDecodeSummary({
    required this.status,
    required this.framesVerified,
    required this.crc8Verified,
    required this.crc16Verified,
    this.pcmMd5Status = PcmMd5Status.notComputed,
    this.failureReason,
  });

  final FlacVerificationStatus status;
  final int framesVerified;
  final bool crc8Verified;
  final bool crc16Verified;
  final PcmMd5Status pcmMd5Status;
  final String? failureReason;
}

/// Streaming FLAC container validator and full-frame integrity verifier.
class FlacVerifier {
  FlacVerifier({FlacFrameVerifierBackend? frameBackend})
    : _frameBackend = frameBackend ?? const IsolateFlacFrameBackend();

  final FlacFrameVerifierBackend _frameBackend;

  /// Verifies [filePath] through Stage A (container + STREAMINFO) and Stage B
  /// (off-UI-isolate synchronous full-frame decode with CRC-8/CRC-16 and
  /// STREAMINFO PCM MD5 checks) without loading the entire file into memory.
  Future<FlacVerificationResult> verifyFile(
    String filePath, {
    void Function(double progress)? onProgress,
    CancellationToken? cancel,
  }) async {
    if (cancel?.isCancelled == true) {
      return FlacVerificationResult(
        isContainerValid: false,
        isStreamInfoValid: false,
        isFrameIntegrityValid: false,
        verificationStatus: FlacVerificationStatus.cancelled,
        verificationMethod: _frameBackend.methodName,
        failureReason: 'Verification cancelled',
      );
    }

    final file = File(filePath);
    if (!await file.exists()) {
      return FlacVerificationResult(
        isContainerValid: false,
        isStreamInfoValid: false,
        isFrameIntegrityValid: false,
        verificationStatus: FlacVerificationStatus.invalidContainer,
        verificationMethod: _frameBackend.methodName,
        failureReason: 'File does not exist',
      );
    }

    final int fileLength = await file.length();
    if (fileLength < 42) {
      return FlacVerificationResult(
        isContainerValid: false,
        isStreamInfoValid: false,
        isFrameIntegrityValid: false,
        verificationStatus: fileLength == 0
            ? FlacVerificationStatus.invalidContainer
            : FlacVerificationStatus.truncated,
        verificationMethod: _frameBackend.methodName,
        failureReason: fileLength == 0
            ? 'File is empty'
            : 'File truncated before STREAMINFO ($fileLength bytes)',
      );
    }

    final raf = await file.open(mode: FileMode.read);
    try {
      // Stage A: Container & STREAMINFO validation.
      final magic = await raf.read(4);
      if (magic.length < 4 ||
          magic[0] != 0x66 ||
          magic[1] != 0x4C ||
          magic[2] != 0x61 ||
          magic[3] != 0x43) {
        return FlacVerificationResult(
          isContainerValid: false,
          isStreamInfoValid: false,
          isFrameIntegrityValid: false,
          verificationStatus: FlacVerificationStatus.invalidContainer,
          verificationMethod: _frameBackend.methodName,
          failureReason: 'Missing fLaC magic signature',
        );
      }

      FlacStreamInfo? streamInfo;
      var offset = 4;
      var isFirstBlock = true;
      var lastBlock = false;

      while (!lastBlock) {
        if (cancel?.isCancelled == true) {
          return FlacVerificationResult(
            isContainerValid: false,
            isStreamInfoValid: false,
            isFrameIntegrityValid: false,
            verificationStatus: FlacVerificationStatus.cancelled,
            verificationMethod: _frameBackend.methodName,
            failureReason: 'Verification cancelled',
          );
        }

        if (offset + 4 > fileLength) {
          return FlacVerificationResult(
            isContainerValid: false,
            isStreamInfoValid: streamInfo != null,
            isFrameIntegrityValid: false,
            verificationStatus: FlacVerificationStatus.truncated,
            verificationMethod: _frameBackend.methodName,
            failureReason: 'Truncated metadata block header at offset $offset',
          );
        }

        final header = await raf.read(4);
        if (header.length < 4) {
          return FlacVerificationResult(
            isContainerValid: false,
            isStreamInfoValid: streamInfo != null,
            isFrameIntegrityValid: false,
            verificationStatus: FlacVerificationStatus.truncated,
            verificationMethod: _frameBackend.methodName,
            failureReason: 'Truncated metadata block header',
          );
        }

        lastBlock = (header[0] & 0x80) != 0;
        final blockType = header[0] & 0x7F;
        final blockLength = (header[1] << 16) | (header[2] << 8) | header[3];
        final dataOffset = offset + 4;

        if (blockType == 127) {
          return FlacVerificationResult(
            isContainerValid: false,
            isStreamInfoValid: false,
            isFrameIntegrityValid: false,
            verificationStatus: FlacVerificationStatus.invalidContainer,
            verificationMethod: _frameBackend.methodName,
            failureReason: 'Invalid metadata block type 127',
          );
        }

        if (isFirstBlock && blockType != 0) {
          return FlacVerificationResult(
            isContainerValid: false,
            isStreamInfoValid: false,
            isFrameIntegrityValid: false,
            verificationStatus: FlacVerificationStatus.invalidStreamInfo,
            verificationMethod: _frameBackend.methodName,
            failureReason: 'First metadata block is not STREAMINFO',
          );
        }

        if (dataOffset + blockLength > fileLength) {
          return FlacVerificationResult(
            isContainerValid: false,
            isStreamInfoValid: streamInfo != null,
            isFrameIntegrityValid: false,
            verificationStatus: FlacVerificationStatus.truncated,
            verificationMethod: _frameBackend.methodName,
            failureReason:
                'Truncated metadata block (type $blockType) at offset $dataOffset',
          );
        }

        if (blockType == 0) {
          if (blockLength != 34) {
            return FlacVerificationResult(
              isContainerValid: true,
              isStreamInfoValid: false,
              isFrameIntegrityValid: false,
              verificationStatus: FlacVerificationStatus.invalidStreamInfo,
              verificationMethod: _frameBackend.methodName,
              failureReason:
                  'Invalid STREAMINFO length $blockLength (expected 34)',
            );
          }
          final rawInfo = await raf.read(34);
          if (rawInfo.length < 34) {
            return FlacVerificationResult(
              isContainerValid: false,
              isStreamInfoValid: false,
              isFrameIntegrityValid: false,
              verificationStatus: FlacVerificationStatus.truncated,
              verificationMethod: _frameBackend.methodName,
              failureReason: 'Truncated STREAMINFO block',
            );
          }
          final parsed = _parseStreamInfo(rawInfo);
          final validationError = _validateStreamInfo(parsed);
          if (validationError != null) {
            return FlacVerificationResult(
              isContainerValid: true,
              isStreamInfoValid: false,
              isFrameIntegrityValid: false,
              sampleRate: parsed.sampleRate > 0 ? parsed.sampleRate : null,
              bitDepth: parsed.bitDepth,
              channels: parsed.channels,
              totalSamples: parsed.totalSamples,
              verificationStatus: FlacVerificationStatus.invalidStreamInfo,
              verificationMethod: _frameBackend.methodName,
              failureReason: validationError,
            );
          }
          streamInfo = parsed;
        } else {
          await raf.setPosition(dataOffset + blockLength);
        }

        isFirstBlock = false;
        offset = dataOffset + blockLength;
      }

      if (streamInfo == null) {
        return FlacVerificationResult(
          isContainerValid: false,
          isStreamInfoValid: false,
          isFrameIntegrityValid: false,
          verificationStatus: FlacVerificationStatus.invalidStreamInfo,
          verificationMethod: _frameBackend.methodName,
          failureReason: 'Missing STREAMINFO block',
        );
      }

      // Close main-isolate RAF before spawning worker isolate (avoids holding
      // duplicate file descriptors on Windows/Android while worker reads).
      final startOffset = offset;
      final decodeSummary = await _frameBackend.verifyFrames(
        filePath: filePath,
        raf: raf,
        audioStartOffset: startOffset,
        fileLength: fileLength,
        streamInfo: streamInfo,
        onProgress: onProgress,
        cancel: cancel,
      );

      final verified = decodeSummary.status == FlacVerificationStatus.verified;
      return FlacVerificationResult(
        isContainerValid: true,
        isStreamInfoValid: true,
        isFrameIntegrityValid: verified,
        sampleRate: streamInfo.sampleRate,
        bitDepth: streamInfo.bitDepth,
        channels: streamInfo.channels,
        totalSamples: streamInfo.totalSamples,
        duration: streamInfo.duration,
        verificationStatus: decodeSummary.status,
        failureReason: decodeSummary.failureReason,
        verificationMethod: _frameBackend.methodName,
        framesVerified: decodeSummary.framesVerified,
        crc8Verified: decodeSummary.crc8Verified,
        crc16Verified: decodeSummary.crc16Verified,
        pcmMd5Status: decodeSummary.pcmMd5Status,
      );
    } on FileSystemException catch (e) {
      return FlacVerificationResult(
        isContainerValid: false,
        isStreamInfoValid: false,
        isFrameIntegrityValid: false,
        verificationStatus: FlacVerificationStatus.verificationError,
        verificationMethod: _frameBackend.methodName,
        failureReason: 'I/O error during verification: ${e.message}',
      );
    } catch (e) {
      return FlacVerificationResult(
        isContainerValid: false,
        isStreamInfoValid: false,
        isFrameIntegrityValid: false,
        verificationStatus: FlacVerificationStatus.verificationError,
        verificationMethod: _frameBackend.methodName,
        failureReason: 'Unexpected verification error: $e',
      );
    } finally {
      await raf.close();
    }
  }

  static FlacStreamInfo _parseStreamInfo(Uint8List data) {
    final bd = ByteData.sublistView(data);
    final minBlockSize = bd.getUint16(0, Endian.big);
    final maxBlockSize = bd.getUint16(2, Endian.big);
    final minFrameSize = (data[4] << 16) | (data[5] << 8) | data[6];
    final maxFrameSize = (data[7] << 16) | (data[8] << 8) | data[9];
    final packed = bd.getUint64(10, Endian.big);
    final sampleRate = (packed >> 44) & 0xFFFFF;
    final channels = ((packed >> 41) & 0x7) + 1;
    final bitDepth = ((packed >> 36) & 0x1F) + 1;
    final totalSamples = packed & 0xFFFFFFFFF;
    final md5 = Uint8List.fromList(data.sublist(18, 34));
    return FlacStreamInfo(
      minBlockSize: minBlockSize,
      maxBlockSize: maxBlockSize,
      minFrameSize: minFrameSize,
      maxFrameSize: maxFrameSize,
      sampleRate: sampleRate,
      channels: channels,
      bitDepth: bitDepth,
      totalSamples: totalSamples,
      md5: md5,
    );
  }

  static String? _validateStreamInfo(FlacStreamInfo info) {
    if (info.minBlockSize < 16 || info.maxBlockSize < info.minBlockSize) {
      return 'Invalid STREAMINFO block sizes '
          '(${info.minBlockSize}..${info.maxBlockSize})';
    }
    if (info.sampleRate <= 0 || info.sampleRate > 655350) {
      return 'Invalid STREAMINFO sample rate ${info.sampleRate}';
    }
    if (info.channels < 1 || info.channels > 8) {
      return 'Invalid STREAMINFO channel count ${info.channels}';
    }
    if (info.bitDepth < 4 || info.bitDepth > 32) {
      return 'Invalid STREAMINFO bit depth ${info.bitDepth}';
    }
    return null;
  }
}

/// Runs [PureDartFlacFrameBackend.verifyFileSync] inside a dedicated worker
/// isolate via [Isolate.spawn], passing only the file path and lightweight
/// control messages (zero file-byte copying across isolates).
class IsolateFlacFrameBackend implements FlacFrameVerifierBackend {
  const IsolateFlacFrameBackend();

  @override
  String get methodName => 'dart_isolate_sync_frame_crc_md5_v2';

  @override
  Future<FlacFrameDecodeSummary> verifyFrames({
    required String filePath,
    required RandomAccessFile raf,
    required int audioStartOffset,
    required int fileLength,
    required FlacStreamInfo streamInfo,
    void Function(double progress)? onProgress,
    CancellationToken? cancel,
  }) async {
    final receivePort = ReceivePort();
    final errorPort = ReceivePort();
    final exitPort = ReceivePort();
    final completer = Completer<FlacFrameDecodeSummary>();

    Isolate? isolate;
    SendPort? cancelPort;
    Timer? cancelPollTimer;
    var cancelledSent = false;

    void finish(FlacFrameDecodeSummary summary) {
      if (!completer.isCompleted) {
        completer.complete(summary);
      }
    }

    receivePort.listen((message) {
      if (message is SendPort) {
        cancelPort = message;
        if (cancel?.isCancelled == true && !cancelledSent) {
          cancelledSent = true;
          cancelPort?.send('cancel');
        }
      } else if (message is double) {
        onProgress?.call(message);
      } else if (message is Map<String, Object?>) {
        final statusName = message['status'] as String;
        final md5Name = message['pcmMd5Status'] as String;
        finish(
          FlacFrameDecodeSummary(
            status: FlacVerificationStatus.values.byName(statusName),
            framesVerified: message['framesVerified'] as int,
            crc8Verified: message['crc8Verified'] as bool,
            crc16Verified: message['crc16Verified'] as bool,
            pcmMd5Status: PcmMd5Status.values.byName(md5Name),
            failureReason: message['failureReason'] as String?,
          ),
        );
      }
    });

    errorPort.listen((err) {
      finish(
        FlacFrameDecodeSummary(
          status: FlacVerificationStatus.verificationError,
          framesVerified: 0,
          crc8Verified: false,
          crc16Verified: false,
          failureReason: 'Verification isolate error: $err',
        ),
      );
    });

    exitPort.listen((_) {
      finish(
        const FlacFrameDecodeSummary(
          status: FlacVerificationStatus.verificationError,
          framesVerified: 0,
          crc8Verified: false,
          crc16Verified: false,
          failureReason: 'Verification isolate exited unexpectedly',
        ),
      );
    });

    if (cancel != null) {
      cancelPollTimer = Timer.periodic(const Duration(milliseconds: 50), (_) {
        if (!cancelledSent && cancel.isCancelled) {
          cancelledSent = true;
          cancelPort?.send('cancel');
        }
      });
    }

    try {
      isolate = await Isolate.spawn<_IsolateVerifyArgs>(
        _isolateEntry,
        _IsolateVerifyArgs(
          replyPort: receivePort.sendPort,
          filePath: filePath,
          audioStartOffset: audioStartOffset,
          fileLength: fileLength,
          streamInfoSampleRate: streamInfo.sampleRate,
          streamInfoChannels: streamInfo.channels,
          streamInfoBitDepth: streamInfo.bitDepth,
          streamInfoTotalSamples: streamInfo.totalSamples,
          streamInfoMd5: streamInfo.md5,
        ),
        onError: errorPort.sendPort,
        onExit: exitPort.sendPort,
      );
      return await completer.future;
    } finally {
      cancelPollTimer?.cancel();
      receivePort.close();
      errorPort.close();
      exitPort.close();
      isolate?.kill(priority: Isolate.immediate);
    }
  }

  static void _isolateEntry(_IsolateVerifyArgs args) {
    final controlPort = ReceivePort();
    var isCancelled = false;
    controlPort.listen((msg) {
      if (msg == 'cancel') {
        isCancelled = true;
      }
    });
    args.replyPort.send(controlPort.sendPort);

    var lastReported = -1.0;
    try {
      final summary = PureDartFlacFrameBackend.verifyFileSync(
        filePath: args.filePath,
        audioStartOffset: args.audioStartOffset,
        fileLength: args.fileLength,
        sampleRate: args.streamInfoSampleRate,
        channels: args.streamInfoChannels,
        bitDepth: args.streamInfoBitDepth,
        totalSamples: args.streamInfoTotalSamples,
        expectedMd5: args.streamInfoMd5,
        isCancelled: () => isCancelled,
        onProgress: (p) {
          if (p - lastReported >= 0.02 || p >= 1.0) {
            lastReported = p;
            args.replyPort.send(p);
          }
        },
      );

      args.replyPort.send(<String, Object?>{
        'status': summary.status.name,
        'framesVerified': summary.framesVerified,
        'crc8Verified': summary.crc8Verified,
        'crc16Verified': summary.crc16Verified,
        'pcmMd5Status': summary.pcmMd5Status.name,
        'failureReason': summary.failureReason,
      });
    } catch (e) {
      args.replyPort.send(<String, Object?>{
        'status': FlacVerificationStatus.verificationError.name,
        'framesVerified': 0,
        'crc8Verified': false,
        'crc16Verified': false,
        'pcmMd5Status': PcmMd5Status.notComputed.name,
        'failureReason': 'Worker verification error: $e',
      });
    } finally {
      controlPort.close();
    }
  }
}

class _IsolateVerifyArgs {
  const _IsolateVerifyArgs({
    required this.replyPort,
    required this.filePath,
    required this.audioStartOffset,
    required this.fileLength,
    required this.streamInfoSampleRate,
    required this.streamInfoChannels,
    required this.streamInfoBitDepth,
    required this.streamInfoTotalSamples,
    required this.streamInfoMd5,
  });

  final SendPort replyPort;
  final String filePath;
  final int audioStartOffset;
  final int fileLength;
  final int streamInfoSampleRate;
  final int streamInfoChannels;
  final int streamInfoBitDepth;
  final int streamInfoTotalSamples;
  final Uint8List streamInfoMd5;
}

/// Synchronous streaming FLAC frame decoder with CRC-8, CRC-16, zero-padding
/// check, and full PCM sample reconstruction for STREAMINFO MD5 verification.
class PureDartFlacFrameBackend implements FlacFrameVerifierBackend {
  const PureDartFlacFrameBackend();

  @override
  String get methodName => 'dart_sync_frame_crc_md5_v2';

  @override
  Future<FlacFrameDecodeSummary> verifyFrames({
    required String filePath,
    required RandomAccessFile raf,
    required int audioStartOffset,
    required int fileLength,
    required FlacStreamInfo streamInfo,
    void Function(double progress)? onProgress,
    CancellationToken? cancel,
  }) async {
    return verifyFileSync(
      filePath: filePath,
      audioStartOffset: audioStartOffset,
      fileLength: fileLength,
      sampleRate: streamInfo.sampleRate,
      channels: streamInfo.channels,
      bitDepth: streamInfo.bitDepth,
      totalSamples: streamInfo.totalSamples,
      expectedMd5: streamInfo.md5,
      isCancelled: () => cancel?.isCancelled == true,
      onProgress: onProgress,
    );
  }

  static FlacFrameDecodeSummary verifyFileSync({
    required String filePath,
    required int audioStartOffset,
    required int fileLength,
    required int sampleRate,
    required int channels,
    required int bitDepth,
    required int totalSamples,
    required Uint8List expectedMd5,
    bool Function()? isCancelled,
    void Function(double progress)? onProgress,
  }) {
    final raf = File(filePath).openSync(mode: FileMode.read);
    try {
      raf.setPositionSync(audioStartOffset);
      final reader = _SyncFlacBitReader(raf, audioStartOffset, fileLength);

      final computeMd5 = expectedMd5.any((b) => b != 0);
      final digestSink = _SingleDigestSink();
      final md5Sink = computeMd5
          ? md5.startChunkedConversion(digestSink)
          : null;
      final bytesPerSample = (bitDepth + 7) ~/ 8;
      Uint8List? pcmScratch;

      var framesVerified = 0;
      var decodedSamples = 0;

      while (!reader.isAtEnd()) {
        if (isCancelled?.call() == true) {
          md5Sink?.close();
          return FlacFrameDecodeSummary(
            status: FlacVerificationStatus.cancelled,
            framesVerified: framesVerified,
            crc8Verified: framesVerified > 0,
            crc16Verified: framesVerified > 0,
            pcmMd5Status: PcmMd5Status.notComputed,
            failureReason: 'Verification cancelled',
          );
        }

        reader.resetFrameCrc();

        final sync = reader.readBitsCrc(14);
        if (sync == null) {
          md5Sink?.close();
          return FlacFrameDecodeSummary(
            status: FlacVerificationStatus.truncated,
            framesVerified: framesVerified,
            crc8Verified: false,
            crc16Verified: false,
            failureReason: 'Truncated frame sync at frame $framesVerified',
          );
        }
        if (sync != 0x3FFE) {
          md5Sink?.close();
          return FlacFrameDecodeSummary(
            status: FlacVerificationStatus.frameIntegrityFailed,
            framesVerified: framesVerified,
            crc8Verified: false,
            crc16Verified: false,
            failureReason: 'Invalid FLAC frame sync at frame $framesVerified',
          );
        }

        final reservedBit = reader.readBitsCrc(1);
        final blockingStrategy = reader.readBitsCrc(1);
        final blockSizeCode = reader.readBitsCrc(4);
        final sampleRateCode = reader.readBitsCrc(4);
        final channelAssign = reader.readBitsCrc(4);
        final sampleSizeCode = reader.readBitsCrc(3);
        final reservedZero = reader.readBitsCrc(1);

        if (reservedBit == null ||
            blockingStrategy == null ||
            blockSizeCode == null ||
            sampleRateCode == null ||
            channelAssign == null ||
            sampleSizeCode == null ||
            reservedZero == null) {
          md5Sink?.close();
          return FlacFrameDecodeSummary(
            status: FlacVerificationStatus.truncated,
            framesVerified: framesVerified,
            crc8Verified: false,
            crc16Verified: false,
            failureReason: 'Truncated frame header at frame $framesVerified',
          );
        }
        if (reservedBit != 0 || reservedZero != 0 || blockSizeCode == 0) {
          md5Sink?.close();
          return FlacFrameDecodeSummary(
            status: FlacVerificationStatus.frameIntegrityFailed,
            framesVerified: framesVerified,
            crc8Verified: false,
            crc16Verified: false,
            failureReason:
                'Invalid frame header flags at frame $framesVerified',
          );
        }
        // Reject reserved sample-rate codes 13, 14, 15.
        if (sampleRateCode >= 13) {
          md5Sink?.close();
          return FlacFrameDecodeSummary(
            status: FlacVerificationStatus.frameIntegrityFailed,
            framesVerified: framesVerified,
            crc8Verified: false,
            crc16Verified: false,
            failureReason:
                'Reserved sample rate code $sampleRateCode at frame $framesVerified',
          );
        }
        // Reject reserved channel assignments 11..15.
        if (channelAssign > 10) {
          md5Sink?.close();
          return FlacFrameDecodeSummary(
            status: FlacVerificationStatus.frameIntegrityFailed,
            framesVerified: framesVerified,
            crc8Verified: false,
            crc16Verified: false,
            failureReason:
                'Reserved channel assignment $channelAssign at frame $framesVerified',
          );
        }

        if (!_skipUtf8Number(reader)) {
          md5Sink?.close();
          return FlacFrameDecodeSummary(
            status: FlacVerificationStatus.frameIntegrityFailed,
            framesVerified: framesVerified,
            crc8Verified: false,
            crc16Verified: false,
            failureReason:
                'Invalid UTF-8 frame/sample number at frame $framesVerified',
          );
        }

        final blockSize = _decodeBlockSize(reader, blockSizeCode);
        final frameSampleRate = _decodeSampleRate(
          reader,
          sampleRateCode,
          sampleRate,
        );
        if (blockSize == null ||
            frameSampleRate == null ||
            frameSampleRate <= 0) {
          md5Sink?.close();
          return FlacFrameDecodeSummary(
            status: blockSize == null
                ? FlacVerificationStatus.truncated
                : FlacVerificationStatus.frameIntegrityFailed,
            framesVerified: framesVerified,
            crc8Verified: false,
            crc16Verified: false,
            failureReason:
                'Invalid or truncated blocksize/samplerate at frame $framesVerified',
          );
        }

        final frameBps = _decodeSampleSize(sampleSizeCode, bitDepth);
        if (frameBps == null) {
          md5Sink?.close();
          return FlacFrameDecodeSummary(
            status: FlacVerificationStatus.frameIntegrityFailed,
            framesVerified: framesVerified,
            crc8Verified: false,
            crc16Verified: false,
            failureReason: 'Invalid sample size code at frame $framesVerified',
          );
        }

        final expectedCrc8 = reader.crc8;
        final actualCrc8 = reader.readBitsCrc16Only(8);
        if (actualCrc8 == null) {
          md5Sink?.close();
          return FlacFrameDecodeSummary(
            status: FlacVerificationStatus.truncated,
            framesVerified: framesVerified,
            crc8Verified: false,
            crc16Verified: false,
            failureReason:
                'Truncated frame header CRC-8 at frame $framesVerified',
          );
        }
        if (expectedCrc8 != actualCrc8) {
          md5Sink?.close();
          return FlacFrameDecodeSummary(
            status: FlacVerificationStatus.frameIntegrityFailed,
            framesVerified: framesVerified,
            crc8Verified: false,
            crc16Verified: false,
            failureReason:
                'Frame header CRC-8 mismatch at frame $framesVerified',
          );
        }

        final frameChannels = channelAssign <= 7 ? channelAssign + 1 : 2;
        if (frameChannels != channels) {
          md5Sink?.close();
          return FlacFrameDecodeSummary(
            status: FlacVerificationStatus.frameIntegrityFailed,
            framesVerified: framesVerified,
            crc8Verified: true,
            crc16Verified: false,
            failureReason:
                'Channel count mismatch ($frameChannels vs $channels)',
          );
        }

        final channelSamples = computeMd5
            ? List<Int64List>.generate(
                frameChannels,
                (_) => Int64List(blockSize),
              )
            : null;

        for (var ch = 0; ch < frameChannels; ch++) {
          final isSideChannel =
              (channelAssign == 8 && ch == 1) ||
              (channelAssign == 9 && ch == 0) ||
              (channelAssign == 10 && ch == 1);
          final subBps = isSideChannel ? frameBps + 1 : frameBps;
          final err = _decodeSubframe(
            reader,
            blockSize,
            subBps,
            channelSamples?[ch],
          );
          if (err != null) {
            md5Sink?.close();
            return FlacFrameDecodeSummary(
              status: err.truncated
                  ? FlacVerificationStatus.truncated
                  : FlacVerificationStatus.frameIntegrityFailed,
              framesVerified: framesVerified,
              crc8Verified: true,
              crc16Verified: false,
              failureReason: '${err.message} (frame $framesVerified, ch $ch)',
            );
          }
        }

        if (!reader.alignToByteAndVerifyZeroPadding()) {
          md5Sink?.close();
          return FlacFrameDecodeSummary(
            status: FlacVerificationStatus.frameIntegrityFailed,
            framesVerified: framesVerified,
            crc8Verified: true,
            crc16Verified: false,
            failureReason:
                'Non-zero frame padding bits at frame $framesVerified',
          );
        }

        final expectedCrc16 = reader.crc16;
        final actualCrc16 = reader.readRawBits(16);
        if (actualCrc16 == null) {
          md5Sink?.close();
          return FlacFrameDecodeSummary(
            status: FlacVerificationStatus.truncated,
            framesVerified: framesVerified,
            crc8Verified: true,
            crc16Verified: false,
            failureReason:
                'Truncated frame footer CRC-16 at frame $framesVerified',
          );
        }
        if (expectedCrc16 != actualCrc16) {
          md5Sink?.close();
          return FlacFrameDecodeSummary(
            status: FlacVerificationStatus.frameIntegrityFailed,
            framesVerified: framesVerified,
            crc8Verified: true,
            crc16Verified: false,
            failureReason:
                'Frame footer CRC-16 mismatch at frame $framesVerified',
          );
        }

        if (md5Sink != null && channelSamples != null) {
          if (channelAssign == 8) {
            final left = channelSamples[0];
            final side = channelSamples[1];
            for (var i = 0; i < blockSize; i++) {
              side[i] = left[i] - side[i];
            }
          } else if (channelAssign == 9) {
            final side = channelSamples[0];
            final right = channelSamples[1];
            for (var i = 0; i < blockSize; i++) {
              side[i] = side[i] + right[i];
            }
          } else if (channelAssign == 10) {
            final midArr = channelSamples[0];
            final sideArr = channelSamples[1];
            for (var i = 0; i < blockSize; i++) {
              var mid = midArr[i];
              final side = sideArr[i];
              mid = (mid << 1) | (side & 1);
              midArr[i] = (mid + side) >> 1;
              sideArr[i] = (mid - side) >> 1;
            }
          }

          final neededBytes = blockSize * frameChannels * bytesPerSample;
          if (pcmScratch == null || pcmScratch.length < neededBytes) {
            pcmScratch = Uint8List(neededBytes);
          }
          var outIdx = 0;
          for (var i = 0; i < blockSize; i++) {
            for (var ch = 0; ch < frameChannels; ch++) {
              var sample = channelSamples[ch][i];
              for (var b = 0; b < bytesPerSample; b++) {
                pcmScratch[outIdx++] = (sample >> (b * 8)) & 0xFF;
              }
            }
          }
          md5Sink.add(Uint8List.sublistView(pcmScratch, 0, neededBytes));
        }

        framesVerified++;
        decodedSamples += blockSize;
        if (fileLength > audioStartOffset) {
          onProgress?.call(
            ((reader.bytesConsumed - audioStartOffset) /
                    (fileLength - audioStartOffset))
                .clamp(0.0, 1.0),
          );
        }
      }

      if (framesVerified == 0) {
        md5Sink?.close();
        return const FlacFrameDecodeSummary(
          status: FlacVerificationStatus.truncated,
          framesVerified: 0,
          crc8Verified: false,
          crc16Verified: false,
          pcmMd5Status: PcmMd5Status.notComputed,
          failureReason: 'No FLAC audio frames found after metadata',
        );
      }

      if (totalSamples > 0 && decodedSamples != totalSamples) {
        md5Sink?.close();
        return FlacFrameDecodeSummary(
          status: FlacVerificationStatus.truncated,
          framesVerified: framesVerified,
          crc8Verified: true,
          crc16Verified: true,
          pcmMd5Status: PcmMd5Status.notComputed,
          failureReason:
              'Truncated stream: decoded $decodedSamples of $totalSamples samples',
        );
      }

      final PcmMd5Status md5Status;
      if (md5Sink == null) {
        md5Status = PcmMd5Status.unavailable;
      } else {
        md5Sink.close();
        final actual = digestSink.value.bytes;
        var match = actual.length == expectedMd5.length;
        if (match) {
          for (var i = 0; i < actual.length; i++) {
            if (actual[i] != expectedMd5[i]) {
              match = false;
              break;
            }
          }
        }
        md5Status = match ? PcmMd5Status.verified : PcmMd5Status.mismatched;
        if (!match) {
          return FlacFrameDecodeSummary(
            status: FlacVerificationStatus.frameIntegrityFailed,
            framesVerified: framesVerified,
            crc8Verified: true,
            crc16Verified: true,
            pcmMd5Status: PcmMd5Status.mismatched,
            failureReason: 'Decoded PCM MD5 does not match STREAMINFO MD5',
          );
        }
      }

      return FlacFrameDecodeSummary(
        status: FlacVerificationStatus.verified,
        framesVerified: framesVerified,
        crc8Verified: true,
        crc16Verified: true,
        pcmMd5Status: md5Status,
      );
    } finally {
      raf.closeSync();
    }
  }

  static bool _skipUtf8Number(_SyncFlacBitReader reader) {
    final first = reader.readBitsCrc(8);
    if (first == null) return false;
    int extraBytes;
    if ((first & 0x80) == 0) {
      extraBytes = 0;
    } else if ((first & 0xE0) == 0xC0) {
      extraBytes = 1;
    } else if ((first & 0xF0) == 0xE0) {
      extraBytes = 2;
    } else if ((first & 0xF8) == 0xF0) {
      extraBytes = 3;
    } else if ((first & 0xFC) == 0xF8) {
      extraBytes = 4;
    } else if ((first & 0xFE) == 0xFC) {
      extraBytes = 5;
    } else if (first == 0xFE) {
      extraBytes = 6;
    } else {
      return false;
    }
    for (var i = 0; i < extraBytes; i++) {
      final b = reader.readBitsCrc(8);
      if (b == null || (b & 0xC0) != 0x80) return false;
    }
    return true;
  }

  static int? _decodeBlockSize(_SyncFlacBitReader reader, int code) {
    switch (code) {
      case 1:
        return 192;
      case 2:
      case 3:
      case 4:
      case 5:
        return 576 << (code - 2);
      case 6:
        final v = reader.readBitsCrc(8);
        return v == null ? null : v + 1;
      case 7:
        final v = reader.readBitsCrc(16);
        return v == null ? null : v + 1;
      case 8:
      case 9:
      case 10:
      case 11:
      case 12:
      case 13:
      case 14:
      case 15:
        return 256 << (code - 8);
      default:
        return null;
    }
  }

  static int? _decodeSampleRate(
    _SyncFlacBitReader reader,
    int code,
    int streamInfoRate,
  ) {
    switch (code) {
      case 0:
        return streamInfoRate;
      case 1:
        return 88200;
      case 2:
        return 176400;
      case 3:
        return 192000;
      case 4:
        return 8000;
      case 5:
        return 16000;
      case 6:
        return 22050;
      case 7:
        return 24000;
      case 8:
        return 32000;
      case 9:
        return 44100;
      case 10:
        return 48000;
      case 11:
        return 96000;
      case 12:
        final khz = reader.readBitsCrc(8);
        return khz == null || khz == 0 ? null : khz * 1000;
      default:
        // Codes 13, 14, 15 are rejected.
        return null;
    }
  }

  static int? _decodeSampleSize(int code, int streamInfoBps) {
    switch (code) {
      case 0:
        return streamInfoBps;
      case 1:
        return 8;
      case 2:
        return 12;
      case 4:
        return 16;
      case 5:
        return 20;
      case 6:
        return 24;
      case 7:
        return 32;
      default:
        return null;
    }
  }

  static _SubframeError? _decodeSubframe(
    _SyncFlacBitReader reader,
    int blockSize,
    int bps,
    Int64List? outSamples,
  ) {
    final zero = reader.readBitsCrc16Only(1);
    final typeCode = reader.readBitsCrc16Only(6);
    final wastedFlag = reader.readBitsCrc16Only(1);
    if (zero == null || typeCode == null || wastedFlag == null) {
      return const _SubframeError('Truncated subframe header', truncated: true);
    }
    if (zero != 0) {
      return const _SubframeError('Invalid subframe padding bit');
    }

    var wastedBits = 0;
    if (wastedFlag == 1) {
      while (true) {
        final b = reader.readBitsCrc16Only(1);
        if (b == null) {
          return const _SubframeError('Truncated wasted bits', truncated: true);
        }
        wastedBits++;
        if (b == 1) break;
        if (wastedBits >= bps) {
          return const _SubframeError('Wasted bits exceed sample bit depth');
        }
      }
    }
    final effectiveBps = math.max(1, bps - wastedBits);

    if (typeCode == 0) {
      final v = reader.readSignedBitsCrc16Only(effectiveBps);
      if (v == null) {
        return const _SubframeError(
          'Truncated CONSTANT subframe',
          truncated: true,
        );
      }
      if (outSamples != null) {
        final val = v << wastedBits;
        for (var i = 0; i < blockSize; i++) {
          outSamples[i] = val;
        }
      }
      return null;
    }

    if (typeCode == 1) {
      for (var i = 0; i < blockSize; i++) {
        final v = reader.readSignedBitsCrc16Only(effectiveBps);
        if (v == null) {
          return const _SubframeError(
            'Truncated VERBATIM subframe',
            truncated: true,
          );
        }
        if (outSamples != null) {
          outSamples[i] = v << wastedBits;
        }
      }
      return null;
    }

    if (typeCode >= 8 && typeCode <= 12) {
      final order = typeCode - 8;
      for (var i = 0; i < order; i++) {
        final v = reader.readSignedBitsCrc16Only(effectiveBps);
        if (v == null) {
          return const _SubframeError(
            'Truncated FIXED warm-up',
            truncated: true,
          );
        }
        if (outSamples != null) {
          outSamples[i] = v;
        }
      }
      final err = _decodeResidual(reader, blockSize, order, outSamples);
      if (err != null) return err;
      if (outSamples != null) {
        for (var i = order; i < blockSize; i++) {
          final r = outSamples[i];
          final pred = switch (order) {
            0 => 0,
            1 => outSamples[i - 1],
            2 => 2 * outSamples[i - 1] - outSamples[i - 2],
            3 =>
              3 * outSamples[i - 1] - 3 * outSamples[i - 2] + outSamples[i - 3],
            4 =>
              4 * outSamples[i - 1] -
                  6 * outSamples[i - 2] +
                  4 * outSamples[i - 3] -
                  outSamples[i - 4],
            _ => 0,
          };
          outSamples[i] = r + pred;
        }
        if (wastedBits > 0) {
          for (var i = 0; i < blockSize; i++) {
            outSamples[i] <<= wastedBits;
          }
        }
      }
      return null;
    }

    if (typeCode >= 32 && typeCode <= 63) {
      final order = typeCode - 31;
      for (var i = 0; i < order; i++) {
        final v = reader.readSignedBitsCrc16Only(effectiveBps);
        if (v == null) {
          return const _SubframeError('Truncated LPC warm-up', truncated: true);
        }
        if (outSamples != null) {
          outSamples[i] = v;
        }
      }
      final precisionRaw = reader.readBitsCrc16Only(4);
      final shift = reader.readSignedBitsCrc16Only(5);
      if (precisionRaw == null || shift == null) {
        return const _SubframeError('Truncated LPC header', truncated: true);
      }
      if (precisionRaw == 15) {
        return const _SubframeError('Invalid LPC coefficient precision 15');
      }
      final coeffBits = precisionRaw + 1;
      final coeffs = outSamples != null ? Int32List(order) : null;
      for (var i = 0; i < order; i++) {
        final c = reader.readSignedBitsCrc16Only(coeffBits);
        if (c == null) {
          return const _SubframeError(
            'Truncated LPC coefficients',
            truncated: true,
          );
        }
        coeffs?[i] = c;
      }
      final err = _decodeResidual(reader, blockSize, order, outSamples);
      if (err != null) return err;
      if (outSamples != null && coeffs != null) {
        for (var i = order; i < blockSize; i++) {
          var sum = 0;
          for (var j = 0; j < order; j++) {
            sum += coeffs[j] * outSamples[i - 1 - j];
          }
          outSamples[i] = outSamples[i] + (sum >> shift);
        }
        if (wastedBits > 0) {
          for (var i = 0; i < blockSize; i++) {
            outSamples[i] <<= wastedBits;
          }
        }
      }
      return null;
    }

    return _SubframeError('Unsupported/invalid subframe type $typeCode');
  }

  static _SubframeError? _decodeResidual(
    _SyncFlacBitReader reader,
    int blockSize,
    int predictorOrder,
    Int64List? outSamples,
  ) {
    final codingMethod = reader.readBitsCrc16Only(2);
    final partitionOrder = reader.readBitsCrc16Only(4);
    if (codingMethod == null || partitionOrder == null) {
      return const _SubframeError('Truncated residual header', truncated: true);
    }
    if (codingMethod > 1) {
      return _SubframeError('Reserved residual coding method $codingMethod');
    }
    final paramBits = codingMethod == 0 ? 4 : 5;
    final escapeParam = codingMethod == 0 ? 15 : 31;
    final numPartitions = 1 << partitionOrder;
    if (blockSize % numPartitions != 0) {
      return const _SubframeError('Invalid residual partition order');
    }

    final samplesPerPartition = blockSize ~/ numPartitions;
    var sampleIdx = predictorOrder;
    for (var p = 0; p < numPartitions; p++) {
      final count = p == 0
          ? samplesPerPartition - predictorOrder
          : samplesPerPartition;
      if (count < 0) {
        return const _SubframeError(
          'Residual partition smaller than predictor order',
        );
      }
      final riceParam = reader.readBitsCrc16Only(paramBits);
      if (riceParam == null) {
        return const _SubframeError(
          'Truncated Rice parameter',
          truncated: true,
        );
      }
      if (riceParam == escapeParam) {
        final rawBits = reader.readBitsCrc16Only(5);
        if (rawBits == null) {
          return const _SubframeError(
            'Truncated Rice escape bits',
            truncated: true,
          );
        }
        if (rawBits == 0) {
          if (outSamples != null) {
            for (var i = 0; i < count; i++) {
              outSamples[sampleIdx++] = 0;
            }
          }
        } else {
          for (var i = 0; i < count; i++) {
            final val = reader.readSignedBitsCrc16Only(rawBits);
            if (val == null) {
              return const _SubframeError(
                'Truncated unencoded residual',
                truncated: true,
              );
            }
            if (outSamples != null) {
              outSamples[sampleIdx++] = val;
            }
          }
        }
      } else {
        for (var i = 0; i < count; i++) {
          var q = 0;
          while (true) {
            final b = reader.readBitsCrc16Only(1);
            if (b == null) {
              return const _SubframeError(
                'Truncated Rice unary quotient',
                truncated: true,
              );
            }
            if (b == 1) break;
            q++;
          }
          var r = 0;
          if (riceParam > 0) {
            final rem = reader.readBitsCrc16Only(riceParam);
            if (rem == null) {
              return const _SubframeError(
                'Truncated Rice remainder',
                truncated: true,
              );
            }
            r = rem;
          }
          if (outSamples != null) {
            final unsigned = (q << riceParam) | r;
            final signed = (unsigned & 1) == 0
                ? (unsigned >> 1)
                : -((unsigned >> 1) + 1);
            outSamples[sampleIdx++] = signed;
          }
        }
      }
    }
    return null;
  }
}

class _SingleDigestSink implements Sink<Digest> {
  late Digest value;

  @override
  void add(Digest data) => value = data;

  @override
  void close() {}
}

class _SubframeError {
  const _SubframeError(this.message, {this.truncated = false});

  final String message;
  final bool truncated;
}

/// Synchronous 64 KB buffered bit-reader with live FLAC CRC-8, CRC-16, and
/// zero-padding validation (zero Future allocations per bit).
class _SyncFlacBitReader {
  _SyncFlacBitReader(this._raf, this._startOffset, this._fileLength)
    : _bytesReadFromFile = _startOffset,
      _chunk = Uint8List(_chunkSize);

  static const int _chunkSize = 64 * 1024;

  final RandomAccessFile _raf;
  final int _startOffset;
  final int _fileLength;
  final Uint8List _chunk;

  int _bufferLen = 0;
  int _bytePos = 0;
  int _bitPos = 0;
  int _bytesReadFromFile;
  int _currentByte = 0;

  int crc8 = 0;
  int crc16 = 0;

  int get bytesConsumed => _bytesReadFromFile - (_bufferLen - _bytePos);

  void resetFrameCrc() {
    crc8 = 0;
    crc16 = 0;
  }

  bool isAtEnd() {
    if (_bitPos > 0) return false;
    if (_bytePos < _bufferLen) return false;
    return !_refill();
  }

  bool _refill() {
    if (_bytesReadFromFile >= _fileLength) return false;
    final toRead = math.min(_chunkSize, _fileLength - _bytesReadFromFile);
    final readCount = _raf.readIntoSync(_chunk, 0, toRead);
    if (readCount <= 0) return false;
    _bufferLen = readCount;
    _bytePos = 0;
    _bytesReadFromFile += readCount;
    return true;
  }

  int? _nextByte({required bool updateCrc8, required bool updateCrc16}) {
    if (_bytePos >= _bufferLen) {
      if (!_refill()) return null;
    }
    final b = _chunk[_bytePos++];
    if (updateCrc8) {
      crc8 = _crc8Table[crc8 ^ b];
    }
    if (updateCrc16) {
      crc16 = ((crc16 << 8) ^ _crc16Table[((crc16 >> 8) ^ b) & 0xFF]) & 0xFFFF;
    }
    return b;
  }

  int? readBitsCrc(int count) =>
      _readBits(count, updateCrc8: true, updateCrc16: true);

  int? readBitsCrc16Only(int count) =>
      _readBits(count, updateCrc8: false, updateCrc16: true);

  int? readRawBits(int count) =>
      _readBits(count, updateCrc8: false, updateCrc16: false);

  int? readSignedBitsCrc16Only(int count) {
    final u = readBitsCrc16Only(count);
    if (u == null) return null;
    final signBit = 1 << (count - 1);
    return (u & signBit) != 0 ? u - (1 << count) : u;
  }

  int? _readBits(
    int count, {
    required bool updateCrc8,
    required bool updateCrc16,
  }) {
    var result = 0;
    var remaining = count;
    while (remaining > 0) {
      if (_bitPos == 0) {
        final b = _nextByte(updateCrc8: updateCrc8, updateCrc16: updateCrc16);
        if (b == null) return null;
        _currentByte = b;
      }
      final available = 8 - _bitPos;
      final take = math.min(available, remaining);
      final shift = available - take;
      final mask = (1 << take) - 1;
      result = (result << take) | ((_currentByte >> shift) & mask);
      _bitPos = (_bitPos + take) % 8;
      remaining -= take;
    }
    return result;
  }

  /// Aligns to the next byte boundary and verifies all padding bits are 0.
  bool alignToByteAndVerifyZeroPadding() {
    if (_bitPos == 0) return true;
    final remaining = 8 - _bitPos;
    final mask = (1 << remaining) - 1;
    final padding = _currentByte & mask;
    _bitPos = 0;
    return padding == 0;
  }

  static final List<int> _crc8Table = List<int>.generate(256, (i) {
    var crc = i;
    for (var j = 0; j < 8; j++) {
      crc = (crc & 0x80) != 0 ? ((crc << 1) ^ 0x07) : (crc << 1);
    }
    return crc & 0xFF;
  });

  static final List<int> _crc16Table = List<int>.generate(256, (i) {
    var crc = i << 8;
    for (var j = 0; j < 8; j++) {
      crc = (crc & 0x8000) != 0 ? ((crc << 1) ^ 0x8005) : (crc << 1);
    }
    return crc & 0xFFFF;
  });
}
