import 'dart:async';
import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:looper_player/core/services/storage/db_service.dart';
import 'package:looper_player/core/utils/logger_helper.dart';
import 'package:looper_player/features/online/data/download_job_store.dart';
import 'package:looper_player/features/online/data/flac_verifier.dart';
import 'package:looper_player/features/online/data/internet_archive_provider.dart';
import 'package:looper_player/features/online/data/online_downloader.dart';
import 'package:looper_player/features/online/data/open_subsonic_provider.dart';
import 'package:looper_player/features/online/data/retry_policy.dart';
import 'package:looper_player/features/online/domain/audio_source_provider.dart';
import 'package:metadata_god/metadata_god.dart';

const String flacWorkerChannelName = 'com.looper.music/flac_worker';
const String flacRuntimeChannelName = 'com.looper.music/flac_runtime';

/// Bridge interface to Android's native `FlacRuntimeBridge` MethodChannel.
abstract interface class FlacRuntimeClient {
  Future<String?> getProcessInstanceId();
  Future<bool> isWorkerLive(String workerId);
  Future<bool> isWorkerLiveForJob(String jobId);
  Future<bool> isJobPoisoned(String jobId, {String? partialPath});
  Future<bool> tryAcquireJobLock(String jobId, {String? partialPath});
  Future<void> releaseJobLock(String jobId);
  Future<bool> updateClaimEpoch(String jobId, String workerId, int claimEpoch);
  Future<bool> isCancellationSignalled(String jobId, String workerId);
  Future<bool> acknowledgeQuiescence({
    required String jobId,
    required String workerId,
    required int claimEpoch,
    required int cancelEpoch,
    required bool sinkClosed,
  });
  Future<bool> enqueueFlacWork(
    String jobId, {
    int initialDelayMs = 0,
    bool replaceExisting = false,
  });
  Future<bool> cancelFlacWork(String jobId);
  Future<bool> deletePartialIfSafe({
    required String jobId,
    required String partialPath,
    required String downloadDir,
    required String token,
    bool alreadyLocked = true,
  });
  Future<bool> renamePartialToFinalNoOverwrite({
    required String jobId,
    required String partialPath,
    required String destPath,
    required String destKey,
    required String downloadDir,
    required String token,
    bool alreadyLocked = true,
  });
}

class MethodChannelFlacRuntimeClient implements FlacRuntimeClient {
  const MethodChannelFlacRuntimeClient([
    this._channel = const MethodChannel(flacRuntimeChannelName),
  ]);

  final MethodChannel _channel;

  @override
  Future<String?> getProcessInstanceId() =>
      _channel.invokeMethod<String>('getProcessInstanceId');

  @override
  Future<bool> isWorkerLive(String workerId) async =>
      (await _channel.invokeMethod<bool>('isWorkerLive', {
        'workerId': workerId,
      })) ??
      false;

  @override
  Future<bool> isWorkerLiveForJob(String jobId) async =>
      (await _channel.invokeMethod<bool>('isWorkerLiveForJob', {
        'jobId': jobId,
      })) ??
      false;

  @override
  Future<bool> isJobPoisoned(String jobId, {String? partialPath}) async =>
      (await _channel.invokeMethod<bool>('isJobPoisoned', {
        'jobId': jobId,
        'partialPath': partialPath,
      })) ??
      false;

  @override
  Future<bool> tryAcquireJobLock(String jobId, {String? partialPath}) async =>
      (await _channel.invokeMethod<bool>('tryAcquireJobLock', {
        'jobId': jobId,
        'partialPath': partialPath,
      })) ??
      false;

  @override
  Future<void> releaseJobLock(String jobId) async {
    await _channel.invokeMethod<bool>('releaseJobLock', {'jobId': jobId});
  }

  @override
  Future<bool> updateClaimEpoch(
    String jobId,
    String workerId,
    int claimEpoch,
  ) async =>
      (await _channel.invokeMethod<bool>('updateClaimEpoch', {
        'jobId': jobId,
        'workerId': workerId,
        'claimEpoch': claimEpoch,
      })) ??
      false;

  @override
  Future<bool> isCancellationSignalled(String jobId, String workerId) async =>
      (await _channel.invokeMethod<bool>('isCancellationSignalled', {
        'jobId': jobId,
        'workerId': workerId,
      })) ??
      false;

  @override
  Future<bool> acknowledgeQuiescence({
    required String jobId,
    required String workerId,
    required int claimEpoch,
    required int cancelEpoch,
    required bool sinkClosed,
  }) async =>
      (await _channel.invokeMethod<bool>('acknowledgeQuiescence', {
        'jobId': jobId,
        'workerId': workerId,
        'claimEpoch': claimEpoch,
        'cancelEpoch': cancelEpoch,
        'sinkClosed': sinkClosed,
      })) ??
      false;

  @override
  Future<bool> enqueueFlacWork(
    String jobId, {
    int initialDelayMs = 0,
    bool replaceExisting = false,
  }) async =>
      (await _channel.invokeMethod<bool>('enqueueFlacWork', {
        'jobId': jobId,
        'initialDelayMs': initialDelayMs,
        'replaceExisting': replaceExisting,
      })) ??
      false;

  @override
  Future<bool> cancelFlacWork(String jobId) async =>
      (await _channel.invokeMethod<bool>('cancelFlacWork', {
        'jobId': jobId,
      })) ??
      false;

  @override
  Future<bool> deletePartialIfSafe({
    required String jobId,
    required String partialPath,
    required String downloadDir,
    required String token,
    bool alreadyLocked = true,
  }) async {
    final res = await _channel.invokeMapMethod<String, dynamic>(
      'deletePartialIfSafe',
      {
        'jobId': jobId,
        'partialPath': partialPath,
        'downloadDir': downloadDir,
        'token': token,
        'alreadyLocked': alreadyLocked,
      },
    );
    return res?['status'] == 'OK';
  }

  @override
  Future<bool> renamePartialToFinalNoOverwrite({
    required String jobId,
    required String partialPath,
    required String destPath,
    required String destKey,
    required String downloadDir,
    required String token,
    bool alreadyLocked = true,
  }) async {
    final res = await _channel.invokeMapMethod<String, dynamic>(
      'renamePartialToFinalNoOverwrite',
      {
        'jobId': jobId,
        'partialPath': partialPath,
        'destPath': destPath,
        'destKey': destKey,
        'downloadDir': downloadDir,
        'token': token,
        'alreadyLocked': alreadyLocked,
      },
    );
    return res?['status'] == 'OK';
  }
}

class _ClosedQuiescentSink implements QuiescentSink {
  @override
  void add(List<int> data) {}

  @override
  Future<void> flush() async {}

  @override
  Future<void> close() async {}

  @override
  Future<void> get done async {}
}

/// Executes a single claimed FLAC download job inside the headless Android
/// WorkManager FlutterEngine, preserving Step 2.1.4 Isar ownership, epoch
/// transitions, transfer quiescence, and crash-safe reconciliation.
class FlacBackgroundExecutor {
  FlacBackgroundExecutor({
    required this.jobStore,
    required this.runtimeClient,
    OpenSubsonicProvider? provider,
    InternetArchiveProvider? internetArchiveProvider,
    FlacVerifier? verifier,
    RetryPolicy? retryPolicy,
    Future<Directory> Function()? downloadDirectoryProvider,
  }) : _provider = provider ?? OpenSubsonicProvider(),
       _internetArchiveProvider =
           internetArchiveProvider ?? InternetArchiveProvider(),
       _verifier = verifier ?? FlacVerifier(),
       _retryPolicy = retryPolicy ?? RetryPolicy(),
       _downloadDirectoryProvider =
           downloadDirectoryProvider ?? DownloadsNotifier.getDownloadDirectory;

  final DownloadJobStore jobStore;
  final FlacRuntimeClient runtimeClient;
  final OpenSubsonicProvider _provider;
  final InternetArchiveProvider _internetArchiveProvider;
  final FlacVerifier _verifier;
  final RetryPolicy _retryPolicy;
  final Future<Directory> Function() _downloadDirectoryProvider;

  bool _stopRequested = false;
  Completer<void>? _inFlightTransfer;
  int? _activeClaimEpoch;

  Future<TransferQuiescenceProof?> _quiesceTransfer({
    required String jobId,
    required String workerId,
    required int claimEpoch,
  }) async {
    _stopRequested = true;
    final inFlight = _inFlightTransfer;
    if (inFlight != null && !inFlight.isCompleted) {
      try {
        await inFlight.future.timeout(const Duration(seconds: 5));
      } catch (_) {
        return null;
      }
    }
    final session = TransferQuiescenceSession(
      jobId: jobId,
      workerId: workerId,
      claimEpoch: claimEpoch,
      sink: _ClosedQuiescentSink(),
    );
    return session.quiesce();
  }

  Future<bool> awaitQuiescence({
    required String jobId,
    required String workerId,
    int? claimEpoch,
    int? cancelEpoch,
  }) async {
    final effectiveClaimEpoch = claimEpoch ?? _activeClaimEpoch ?? 0;
    final proof = await _quiesceTransfer(
      jobId: jobId,
      workerId: workerId,
      claimEpoch: effectiveClaimEpoch,
    );
    if (proof == null) return false;
    final effectiveCancelEpoch =
        (cancelEpoch != null && cancelEpoch > effectiveClaimEpoch)
        ? cancelEpoch
        : effectiveClaimEpoch + 1;
    await runtimeClient.acknowledgeQuiescence(
      jobId: jobId,
      workerId: workerId,
      claimEpoch: effectiveClaimEpoch,
      cancelEpoch: effectiveCancelEpoch,
      sinkClosed: true,
    );
    return true;
  }

  Future<Map<String, dynamic>> executeJob({
    required String jobId,
    required String workerId,
    required String processInstanceId,
  }) async {
    _stopRequested = false;
    _inFlightTransfer = null;
    _activeClaimEpoch = null;

    if (await runtimeClient.isJobPoisoned(jobId)) {
      return <String, dynamic>{
        'status': 'failure',
        'reason': 'Job lock is poisoned until process restart',
      };
    }

    final claimed = await jobStore.claimForExecution(
      jobId,
      workerId: workerId,
      processInstanceId: processInstanceId,
      isPoisoned: (id, partialPath) => false,
    );
    if (claimed == null) {
      return <String, dynamic>{
        'status': 'claim_rejected',
        'reason': 'claim_rejected_or_not_runnable',
      };
    }

    var currentEpoch = claimed.epoch;
    final claimEpoch = claimed.claimEpoch ?? currentEpoch;
    _activeClaimEpoch = claimEpoch;
    await runtimeClient.updateClaimEpoch(jobId, workerId, claimEpoch);

    Directory? downloadDir;
    File? partialFile;

    Future<bool> checkCancelled() async {
      if (_stopRequested) return true;
      if (await runtimeClient.isCancellationSignalled(jobId, workerId)) {
        _stopRequested = true;
        return true;
      }
      final latest = await jobStore.getByJobId(jobId);
      if (latest == null || latest.status == DownloadJobStatus.cancelled) {
        _stopRequested = true;
        return true;
      }
      return false;
    }

    final cancelToken = CancellationToken(() => _stopRequested);
    final pollTimer = Timer.periodic(const Duration(milliseconds: 250), (_) {
      unawaited(checkCancelled());
    });

    try {
      final dir = await _downloadDirectoryProvider();
      downloadDir = dir;

      final query = RecordingQuery(
        requestId: claimed.sourceTrackId.isNotEmpty
            ? claimed.sourceTrackId
            : claimed.requestId,
        title: claimed.title,
        artist: claimed.artist,
        album: claimed.album,
        durationMs: claimed.durationMs,
        year: claimed.year,
        thumbnail: claimed.thumbnail,
        preferredFormat: AudioFormat.flac,
        allowLossyFallback: false,
      );

      AudioSourceProvider chosenProvider = _provider;
      SourceMatch? match;
      if (claimed.providerId == 'internet_archive') {
        chosenProvider = _internetArchiveProvider;
        match = await _internetArchiveProvider.resolveMatch(query, cancelToken);
      } else {
        match = await _provider.resolveMatch(query, cancelToken);
        if (match == null) {
          chosenProvider = _internetArchiveProvider;
          match = await _internetArchiveProvider.resolveMatch(
            query,
            cancelToken,
          );
        }
      }
      if (await checkCancelled()) {
        return await _handleStop(
          jobId: jobId,
          workerId: workerId,
          claimEpoch: claimEpoch,
          processInstanceId: processInstanceId,
          downloadDir: downloadDir,
          partialPath: partialFile?.path,
        );
      }
      if (match == null) {
        await jobStore.transitionState(
          jobId,
          expectedEpoch: currentEpoch,
          toStatus: DownloadJobStatus.failed,
          clearOwnership: true,
          lastFailureClass: 'no_source_match',
          failureReason: 'No lossless source match found',
        );
        return <String, dynamic>{
          'status': 'failure',
          'reason': 'No lossless source match found',
        };
      }

      final baseName = getTargetFileName(
        claimed.artist ?? '',
        claimed.title,
        extension: match.format.extension,
      );
      final File finalFile;
      if (claimed.partialPath != null &&
          claimed.destinationPath != null &&
          DownloadJobStore.isSafePartialPath(claimed.partialPath!, dir) &&
          !await File(claimed.destinationPath!).exists()) {
        finalFile = File(claimed.destinationPath!);
        partialFile = File(claimed.partialPath!);
      } else {
        finalFile = resolveUniqueFile(dir, baseName);
        partialFile = File('${finalFile.path}.partial');
      }

      final resumeFromByte = await partialFile.exists()
          ? await partialFile.length()
          : 0;

      final updated = await jobStore.transitionState(
        jobId,
        expectedEpoch: currentEpoch,
        toStatus: DownloadJobStatus.downloading,
        serverId: match.sourceServerId,
        sourceTrackId: match.sourceTrackId,
        partialPath: partialFile.path,
        destinationPath: finalFile.path,
        downloadedBytes: resumeFromByte,
      );
      if (!updated) {
        return await _handleStop(
          jobId: jobId,
          workerId: workerId,
          claimEpoch: claimEpoch,
          processInstanceId: processInstanceId,
          downloadDir: downloadDir,
          partialPath: partialFile.path,
        );
      }
      currentEpoch++;

      final transferDone = Completer<void>();
      _inFlightTransfer = transferDone;
      final SourceDownloadResult result;
      try {
        void onMeta({
          int? downloadedBytes,
          int? expectedBytes,
          String? etag,
          String? lastModified,
        }) {
          if (!_stopRequested) {
            unawaited(
              jobStore
                  .transitionState(
                    jobId,
                    expectedEpoch: currentEpoch,
                    toStatus: DownloadJobStatus.downloading,
                    expectedWorkerId: workerId,
                    expectedClaimEpoch: claimEpoch,
                    downloadedBytes: downloadedBytes,
                    expectedBytes: expectedBytes,
                    etag: etag,
                    lastModified: lastModified,
                  )
                  .then((ok) {
                    if (ok) currentEpoch++;
                  }),
            );
          }
        }

        if (chosenProvider is InternetArchiveProvider) {
          result = await chosenProvider.downloadResumable(
            match,
            partialFile,
            resumeFromByte: resumeFromByte,
            expectedEtag: claimed.etag,
            expectedLastModified: claimed.lastModified,
            expectedTotalBytes: claimed.expectedBytes,
            onTransferMetadata: onMeta,
            onProgress: (_) {},
            cancel: cancelToken,
          );
        } else {
          result = await _provider.downloadResumable(
            match,
            partialFile,
            resumeFromByte: resumeFromByte,
            expectedEtag: claimed.etag,
            expectedLastModified: claimed.lastModified,
            expectedTotalBytes: claimed.expectedBytes,
            onTransferMetadata: onMeta,
            onProgress: (_) {},
            cancel: cancelToken,
            preservePartialOnCancel: true,
          );
        }
      } finally {
        if (!transferDone.isCompleted) {
          transferDone.complete();
        }
      }

      if (await checkCancelled()) {
        return await _handleStop(
          jobId: jobId,
          workerId: workerId,
          claimEpoch: claimEpoch,
          processInstanceId: processInstanceId,
          downloadDir: downloadDir,
          partialPath: partialFile.path,
        );
      }

      final verifyingOk = await jobStore.transitionState(
        jobId,
        expectedEpoch: currentEpoch,
        toStatus: DownloadJobStatus.verifying,
        downloadedBytes: await partialFile.exists()
            ? await partialFile.length()
            : 0,
        expectedBytes: result.expectedBytes,
        etag: result.etag,
        lastModified: result.lastModified,
      );
      if (!verifyingOk) {
        return await _handleStop(
          jobId: jobId,
          workerId: workerId,
          claimEpoch: claimEpoch,
          processInstanceId: processInstanceId,
          downloadDir: downloadDir,
          partialPath: partialFile.path,
        );
      }
      currentEpoch++;

      final verification = await _verifier.verifyFile(
        partialFile.path,
        cancel: cancelToken,
      );
      if (verification.verificationStatus == FlacVerificationStatus.cancelled ||
          await checkCancelled()) {
        return await _handleStop(
          jobId: jobId,
          workerId: workerId,
          claimEpoch: claimEpoch,
          processInstanceId: processInstanceId,
          downloadDir: downloadDir,
          partialPath: partialFile.path,
        );
      }
      if (!verification.verificationStatus.isVerified) {
        throw FlacIntegrityException(verification);
      }

      final destKey = DownloadJobStore.buildCanonicalDestKey(finalFile.path);
      final reserved = await jobStore.reserveDestination(
        jobId: jobId,
        canonicalDestKey: destKey,
        displayDestPath: finalFile.path,
        expectedEpoch: currentEpoch,
        workerId: workerId,
        processInstanceId: processInstanceId,
      );
      if (!reserved) {
        await jobStore.transitionState(
          jobId,
          expectedEpoch: currentEpoch,
          toStatus: DownloadJobStatus.failed,
          expectedWorkerId: workerId,
          expectedClaimEpoch: claimEpoch,
          clearOwnership: true,
          lastFailureClass: 'destination_reservation_conflict',
          failureReason: 'Destination reservation conflict',
        );
        return <String, dynamic>{
          'status': 'failure',
          'reason': 'Destination reservation conflict',
        };
      }
      currentEpoch++;

      final renamed = await runtimeClient.renamePartialToFinalNoOverwrite(
        jobId: jobId,
        partialPath: partialFile.path,
        destPath: finalFile.path,
        destKey: destKey,
        downloadDir: dir.path,
        token: workerId,
        alreadyLocked: true,
      );
      if (!renamed) {
        await jobStore.releaseDestinationReservation(
          canonicalDestKey: destKey,
          jobId: jobId,
          expectedWorkerId: workerId,
          expectedClaimEpoch: claimEpoch,
        );
        await jobStore.transitionState(
          jobId,
          expectedEpoch: currentEpoch,
          toStatus: DownloadJobStatus.failed,
          expectedWorkerId: workerId,
          expectedClaimEpoch: claimEpoch,
          clearOwnership: true,
          lastFailureClass: 'native_rename_failed',
          failureReason: 'Native renamePartialToFinalNoOverwrite failed',
        );
        return <String, dynamic>{
          'status': 'failure',
          'reason': 'Native renamePartialToFinalNoOverwrite failed',
        };
      }

      final song = Song()
        ..path = finalFile.path
        ..title = claimed.title
        ..artist = claimed.artist
        ..album = claimed.album
        ..duration =
            verification.duration?.inMilliseconds ?? claimed.durationMs
        ..year = claimed.year
        ..dateAdded = DateTime.now();

      final reconciled = await jobStore.completeLibraryReconciliation(
        jobId,
        expectedEpoch: currentEpoch,
        song: song,
        expectedWorkerId: workerId,
        expectedClaimEpoch: claimEpoch,
        canonicalDestKey: destKey,
      );
      if (!reconciled) {
        return <String, dynamic>{
          'status': 'failure',
          'reason': 'Library reconciliation failed',
        };
      }

      return <String, dynamic>{'status': 'success'};
    } catch (e, s) {
      LoggerHelper.write('FlacBackgroundExecutor[$jobId]: error=$e', e, s);
      if (await checkCancelled()) {
        return await _handleStop(
          jobId: jobId,
          workerId: workerId,
          claimEpoch: claimEpoch,
          processInstanceId: processInstanceId,
          downloadDir: downloadDir,
          partialPath: partialFile?.path,
        );
      }
      final classification = FailureClassifier.classify(e);
      final nextRetryAt = classification.isTransient
          ? _retryPolicy.computeNextRetryAt(
              currentRetryCount: claimed.retryCount,
              retryAfter: classification.retryAfter,
            )
          : null;
      if (nextRetryAt != null) {
        final proof = await _quiesceTransfer(
          jobId: jobId,
          workerId: workerId,
          claimEpoch: claimEpoch,
        );
        if (proof != null) {
          final handedOff = await jobStore.scheduleRetryHandoff(
            jobId,
            expectedEpoch: currentEpoch,
            quiescence: proof,
            expectedWorkerId: workerId,
            expectedClaimEpoch: claimEpoch,
            nextRetryAt: nextRetryAt,
            lastFailureClass: classification.reasonCode,
            failureReason: e.toString(),
          );
          if (handedOff) {
            final delayMs = nextRetryAt
                .difference(DateTime.now())
                .inMilliseconds
                .clamp(0, 86400000);
            final enqueued = await runtimeClient.enqueueFlacWork(
              jobId,
              initialDelayMs: delayMs,
              replaceExisting: true,
            );
            if (enqueued) {
              await jobStore.markWorkManagerEnqueued(
                jobId,
                expectedEpoch: currentEpoch + 1,
              );
            }
            return <String, dynamic>{
              'status': 'retry_handoff',
              'nextRetryAtMs': nextRetryAt.millisecondsSinceEpoch,
            };
          }
        }
      }
      await jobStore.transitionState(
        jobId,
        expectedEpoch: currentEpoch,
        toStatus: DownloadJobStatus.failed,
        clearOwnership: true,
        lastFailureClass: classification.reasonCode,
        failureReason: e.toString(),
      );
      return <String, dynamic>{'status': 'failure', 'reason': e.toString()};
    } finally {
      pollTimer.cancel();
    }
  }

  Future<Map<String, dynamic>> _handleStop({
    required String jobId,
    required String workerId,
    required int claimEpoch,
    required String processInstanceId,
    Directory? downloadDir,
    String? partialPath,
  }) async {
    final latest = await jobStore.getByJobId(jobId);
    final quiescent = await awaitQuiescence(
      jobId: jobId,
      workerId: workerId,
      claimEpoch: claimEpoch,
      cancelEpoch: latest?.cancelEpoch,
    );
    if (quiescent && latest?.status == DownloadJobStatus.cancelled) {
      if (partialPath != null && downloadDir != null) {
        await runtimeClient.deletePartialIfSafe(
          jobId: jobId,
          partialPath: partialPath,
          downloadDir: downloadDir.path,
          token: workerId,
          alreadyLocked: true,
        );
      }
      await jobStore.finalizeCancellationCleanup(
        jobId,
        expectedWorkerId: workerId,
        currentProcessInstanceId: processInstanceId,
        expectedCancelEpoch: latest?.cancelEpoch,
      );
    }
    return <String, dynamic>{'status': 'cancelled'};
  }
}

/// Production headless Dart entrypoint invoked by Android `FlacDownloadWorker`.
@pragma('vm:entry-point')
Future<void> flacBackgroundMain() async {
  WidgetsFlutterBinding.ensureInitialized();

  await DbService.init();
  try {
    await MetadataGod.initialize();
  } catch (e, s) {
    LoggerHelper.write('flacBackgroundMain: MetadataGod init failed', e, s);
  }

  const runtimeClient = MethodChannelFlacRuntimeClient();
  final executor = FlacBackgroundExecutor(
    jobStore: IsarDownloadJobStore(DbService.isar),
    runtimeClient: runtimeClient,
  );

  const workerChannel = MethodChannel(flacWorkerChannelName);
  workerChannel.setMethodCallHandler((call) async {
    final args = (call.arguments as Map?)?.cast<String, dynamic>() ?? const {};
    switch (call.method) {
      case 'executeJob':
        final jobId = args['jobId'] as String? ?? '';
        final workerId = args['workerId'] as String? ?? '';
        final processInstanceId = args['processInstanceId'] as String? ?? '';
        return executor.executeJob(
          jobId: jobId,
          workerId: workerId,
          processInstanceId: processInstanceId,
        );
      case 'awaitQuiescence':
        final jobId = args['jobId'] as String? ?? '';
        final workerId = args['workerId'] as String? ?? '';
        final claimEpoch = args['claimEpoch'] as int?;
        final cancelEpoch = args['cancelEpoch'] as int?;
        return executor.awaitQuiescence(
          jobId: jobId,
          workerId: workerId,
          claimEpoch: claimEpoch,
          cancelEpoch: cancelEpoch,
        );
      default:
        throw MissingPluginException('Unknown flac_worker method: ${call.method}');
    }
  });

  await workerChannel.invokeMethod<bool>('workerReady');
}
