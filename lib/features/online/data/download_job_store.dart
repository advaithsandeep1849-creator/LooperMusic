import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:isar_community/isar.dart';
import 'package:looper_player/features/library/domain/models/models.dart';
import 'package:looper_player/features/online/data/transfer_quiescence.dart';
import 'package:path/path.dart' as p;

export 'package:looper_player/features/online/data/transfer_quiescence.dart';

typedef WorkerLivenessCheck = bool Function(String? workerId);
typedef PoisonedJobCheck = bool Function(String jobId, String? partialPath);
typedef JobLockTryAcquire = Future<bool> Function(String jobId, String? partialPath);
typedef JobLockRelease = Future<void> Function(String jobId, String? partialPath);

/// Lifecycle states for persisted OpenSubsonic FLAC [DownloadJob] records.
abstract final class DownloadJobStatus {
  static const queued = 'queued';
  static const downloading = 'downloading';
  static const verifying = 'verifying';
  static const reconcilingLibrary = 'reconciling_library';
  static const retrying = 'retrying';
  static const completed = 'completed';
  static const failed = 'failed';
  static const cancelled = 'cancelled';

  static const activeOrPending = {
    queued,
    downloading,
    verifying,
    reconcilingLibrary,
    retrying,
  };
}

/// Persistence contract for crash-safe FLAC download jobs.
abstract interface class DownloadJobStore {
  /// Explicit desktop-platform predicate (Windows, macOS, Linux).
  /// Android and iOS must never use unlocked desktop recovery.
  static bool isDesktopOs({
    required bool isWindows,
    required bool isMacOS,
    required bool isLinux,
  }) => isWindows || isMacOS || isLinux;

  static bool get isDesktopPlatform => isDesktopOs(
    isWindows: Platform.isWindows,
    isMacOS: Platform.isMacOS,
    isLinux: Platform.isLinux,
  );

  /// Builds a stable composite job ID from [providerId], [serverId], and
  /// [sourceTrackId] so distinct servers/recordings never collide.
  static String buildJobId({
    required String providerId,
    required String serverId,
    required String sourceTrackId,
  }) {
    final cleanProvider = providerId.trim();
    final cleanServer = serverId.trim().isEmpty ? 'default' : serverId.trim();
    final cleanTrack = sourceTrackId.trim();
    return '$cleanProvider:$cleanServer:$cleanTrack';
  }

  /// Builds a collision-resistant SHA-256 canonical job ID covering every
  /// output-defining field ([providerId], [serverId], [sourceTrackId],
  /// [preferredFormat], [qualityPreference], [destinationRootId]).
  static String buildCanonicalJobId({
    required String providerId,
    required String serverId,
    required String sourceTrackId,
    String preferredFormat = 'flac',
    String qualityPreference = 'lossless',
    String destinationRootId = 'default',
  }) {
    final canonicalPayload = jsonEncode(<String>[
      providerId.trim(),
      serverId.trim().isEmpty ? 'default' : serverId.trim(),
      sourceTrackId.trim(),
      preferredFormat.trim().toLowerCase(),
      qualityPreference.trim().toLowerCase(),
      destinationRootId.trim(),
    ]);
    return sha256.convert(utf8.encode(canonicalPayload)).toString();
  }

  /// Builds a job-exclusive `.partial` path inside [downloadDir] using the
  /// full 64-char SHA-256 hex digest of [jobId].
  static String buildJobPartialPath(Directory downloadDir, String jobId) {
    final digest = sha256.convert(utf8.encode(jobId)).toString();
    return p.join(downloadDir.path, '.looper_part_$digest.partial');
  }

  /// Builds a conservative canonical reservation key for [destPath] by
  /// resolving symlinks on the existing parent directory and lowercasing the
  /// basename for collision safety across case-insensitive & case-sensitive mounts.
  static String buildCanonicalDestKey(String destPath) {
    final normalized = p.normalize(destPath);
    final parent = p.dirname(normalized);
    final base = p.basename(normalized).toLowerCase();
    String resolvedParent;
    try {
      final parentDir = Directory(parent);
      resolvedParent = parentDir.existsSync()
          ? parentDir.resolveSymbolicLinksSync()
          : p.canonicalize(parent);
    } catch (_) {
      resolvedParent = p.canonicalize(parent);
    }
    return p.join(resolvedParent, base);
  }

  /// Returns `true` only if [partialPath] resolves strictly inside
  /// [expectedDownloadDir] and ends with `.partial` (path-traversal guard).
  static bool isSafePartialPath(
    String partialPath,
    Directory expectedDownloadDir,
  ) {
    if (partialPath.trim().isEmpty) return false;
    final canonicalDir = p.canonicalize(expectedDownloadDir.path);
    final canonicalFile = p.canonicalize(partialPath);
    if (!canonicalFile.endsWith('.partial')) return false;
    return p.isWithin(canonicalDir, canonicalFile);
  }

  Future<DownloadJob?> getByJobId(String jobId);

  /// Persists a new queued [DownloadJob] if no active/pending job with [jobId]
  /// exists. Re-queues terminal jobs (`completed`, `failed`, `cancelled`) with
  /// an incremented `epoch`.
  Future<({DownloadJob job, bool created})> enqueueIfAbsent({
    required String jobId,
    required String providerId,
    required String serverId,
    required String sourceTrackId,
    required String requestId,
    required String title,
    String? artist,
    String? album,
    int? durationMs,
    int? year,
    String? thumbnail,
    String? isrc,
    String preferredFormat = 'flac',
  });

  /// Atomically transitions [jobId] to [toStatus] only if the persisted
  /// `epoch` matches [expectedEpoch], optional [expectedWorkerId] /
  /// [expectedClaimEpoch] match, and the job is not already `cancelled`.
  /// Returns `false` if the update is stale and was rejected.
  Future<bool> transitionState(
    String jobId, {
    required int expectedEpoch,
    required String toStatus,
    String? expectedWorkerId,
    int? expectedClaimEpoch,
    bool clearOwnership = false,
    bool? workManagerEnqueuePending,
    String? serverId,
    String? sourceTrackId,
    String? partialPath,
    String? destinationPath,
    int? downloadedBytes,
    int? expectedBytes,
    String? etag,
    String? lastModified,
    int? retryCount,
    DateTime? nextRetryAt,
    bool clearNextRetryAt = false,
    String? lastFailureClass,
    String? failureReason,
  });

  /// Atomically claims [jobId] for execution inside a single write transaction.
  ///
  /// Permits a claim only when `status == queued`, (`status == retrying` and
  /// `nextRetryAt == null || !nextRetryAt.isAfter(now)`), or (`downloading` /
  /// `verifying` whose previous owner is dead/inactive). Rejects poisoned jobs
  /// and live owners. Increments `epoch`, sets `claimEpoch`, assigns
  /// [workerId]/[processInstanceId]/[claimedAt], clears `nextRetryAt`, and
  /// increments `retryCount` only when claiming a previously `retrying` job.
  Future<DownloadJob?> claimForExecution(
    String jobId, {
    DateTime? now,
    String? workerId,
    String? processInstanceId,
    WorkerLivenessCheck? isWorkerLive,
    PoisonedJobCheck? isPoisoned,
  });

  /// Atomically transitions an owned job to `retrying`, persists [nextRetryAt],
  /// clears ownership, sets `workManagerEnqueuePending`, and advances `epoch`.
  ///
  /// Requires a verified [TransferQuiescenceProof] matching [jobId],
  /// [expectedWorkerId], and [expectedClaimEpoch].
  Future<bool> scheduleRetryHandoff(
    String jobId, {
    required int expectedEpoch,
    required TransferQuiescenceProof quiescence,
    required String expectedWorkerId,
    required int expectedClaimEpoch,
    required DateTime nextRetryAt,
    required String lastFailureClass,
    required String failureReason,
    bool setWorkManagerEnqueuePending = true,
  });

  /// Guarded operation to clear `workManagerEnqueuePending` after WorkManager
  /// enqueue succeeds.
  Future<bool> markWorkManagerEnqueued(String jobId, {int? expectedEpoch});

  /// Idempotently persists cancellation. First cancellation increments `epoch`
  /// and records `cancelEpoch` while retaining any active worker ownership so
  /// the worker can quiesce before cleanup. Repeated calls return the existing
  /// epoch without incrementing it.
  Future<int?> cancelJob(String jobId);

  /// Authorizes and commits cleanup for a `cancelled` job under all three
  /// approved cases (live worker ack, unowned job, or dead-process recovery).
  Future<bool> finalizeCancellationCleanup(
    String jobId, {
    String? expectedWorkerId,
    required String currentProcessInstanceId,
    int? expectedCancelEpoch,
  });

  /// Atomically reserves [canonicalDestKey] for [jobId] and transitions the
  /// job to `reconcilingLibrary` while retaining worker ownership.
  Future<bool> reserveDestination({
    required String jobId,
    required String canonicalDestKey,
    required String displayDestPath,
    required int expectedEpoch,
    String? workerId,
    String? processInstanceId,
  });

  /// Atomically upserts [song], transitions [jobId] to `completed`, clears
  /// ownership, and deletes any matching [DestinationReservation] in a single
  /// Isar transaction.
  Future<bool> completeLibraryReconciliation(
    String jobId, {
    required int expectedEpoch,
    required Song song,
    String? expectedWorkerId,
    int? expectedClaimEpoch,
    String? canonicalDestKey,
    bool allowReservationFreeCompletion = false,
    Future<void> Function()? syncCatalogInTxn,
  });

  /// Releases a worker-owned [DestinationReservation]. Requires exact
  /// [jobId], [expectedWorkerId], and [expectedClaimEpoch].
  Future<bool> releaseDestinationReservation({
    required String canonicalDestKey,
    required String jobId,
    required String expectedWorkerId,
    required int expectedClaimEpoch,
  });

  /// Explicitly authorized recovery cleanup for a [DestinationReservation]
  /// when no live worker in [currentProcessInstanceId] owns the job.
  Future<bool> releaseDestinationReservationForRecovery({
    required String canonicalDestKey,
    required String jobId,
    required String currentProcessInstanceId,
    bool allowDestExists = false,
  });

  Future<DestinationReservation?> getDestinationReservation(
    String canonicalDestKey,
  );

  Future<DestinationReservation?> getDestinationReservationByJobId(String jobId);

  /// Recovers `queued`, `downloading`, `verifying`, `reconcilingLibrary`, and
  /// `retrying` jobs after process restart or worker stop, skipping any job
  /// owned by a live worker in [currentProcessInstanceId]. Never resurrects
  /// `cancelled`, `completed`, or `failed` jobs.
  Future<List<DownloadJob>> recoverInterruptedJobs({
    String? currentProcessInstanceId,
    WorkerLivenessCheck? isWorkerLive,
    JobLockTryAcquire? tryAcquireJobLock,
    JobLockRelease? releaseJobLock,
    bool allowUnlockedDesktopRecovery = false,
  });

  /// Conservatively deletes `.partial` files directly inside [downloadDir] that
  /// are not referenced by any active/pending [DownloadJob].
  Future<int> cleanupOrphanPartials(Directory downloadDir);
}

/// Production [DownloadJobStore] backed by Isar transactions.
class IsarDownloadJobStore implements DownloadJobStore {
  IsarDownloadJobStore(this._isar);

  final Isar _isar;

  @override
  Future<DownloadJob?> getByJobId(String jobId) {
    return _isar.downloadJobs.where().jobIdEqualTo(jobId).findFirst();
  }

  @override
  Future<({DownloadJob job, bool created})> enqueueIfAbsent({
    required String jobId,
    required String providerId,
    required String serverId,
    required String sourceTrackId,
    required String requestId,
    required String title,
    String? artist,
    String? album,
    int? durationMs,
    int? year,
    String? thumbnail,
    String? isrc,
    String preferredFormat = 'flac',
  }) {
    return _isar.writeTxn(() async {
      final existing = await _isar.downloadJobs
          .where()
          .jobIdEqualTo(jobId)
          .findFirst();
      final now = DateTime.now();

      if (existing != null) {
        if (DownloadJobStatus.activeOrPending.contains(existing.status)) {
          return (job: existing, created: false);
        }
        existing
          ..providerId = providerId
          ..serverId = serverId
          ..sourceTrackId = sourceTrackId
          ..requestId = requestId
          ..title = title
          ..artist = artist
          ..album = album
          ..durationMs = durationMs
          ..year = year
          ..thumbnail = thumbnail
          ..isrc = isrc
          ..preferredFormat = preferredFormat
          ..partialPath = null
          ..destinationPath = null
          ..downloadedBytes = 0
          ..expectedBytes = null
          ..etag = null
          ..lastModified = null
          ..activeWorkerId = null
          ..activeProcessInstanceId = null
          ..claimedAt = null
          ..claimEpoch = null
          ..cancelEpoch = null
          ..workManagerEnqueuePending = false
          ..retryCount = 0
          ..nextRetryAt = null
          ..lastFailureClass = null
          ..failureReason = null
          ..status = DownloadJobStatus.queued
          ..epoch = existing.epoch + 1
          ..updatedAt = now;
        await _isar.downloadJobs.put(existing);
        return (job: existing, created: true);
      }

      final job = DownloadJob()
        ..jobId = jobId
        ..providerId = providerId
        ..serverId = serverId
        ..sourceTrackId = sourceTrackId
        ..requestId = requestId
        ..title = title
        ..artist = artist
        ..album = album
        ..durationMs = durationMs
        ..year = year
        ..thumbnail = thumbnail
        ..isrc = isrc
        ..preferredFormat = preferredFormat
        ..status = DownloadJobStatus.queued
        ..epoch = 1
        ..createdAt = now
        ..updatedAt = now;
      await _isar.downloadJobs.put(job);
      return (job: job, created: true);
    });
  }

  @override
  Future<bool> transitionState(
    String jobId, {
    required int expectedEpoch,
    required String toStatus,
    String? expectedWorkerId,
    int? expectedClaimEpoch,
    bool clearOwnership = false,
    bool? workManagerEnqueuePending,
    String? serverId,
    String? sourceTrackId,
    String? partialPath,
    String? destinationPath,
    int? downloadedBytes,
    int? expectedBytes,
    String? etag,
    String? lastModified,
    int? retryCount,
    DateTime? nextRetryAt,
    bool clearNextRetryAt = false,
    String? lastFailureClass,
    String? failureReason,
  }) {
    return _isar.writeTxn(() async {
      final job = await _isar.downloadJobs
          .where()
          .jobIdEqualTo(jobId)
          .findFirst();
      if (job == null ||
          job.epoch != expectedEpoch ||
          job.status == DownloadJobStatus.cancelled) {
        return false;
      }
      if (expectedWorkerId != null && job.activeWorkerId != expectedWorkerId) {
        return false;
      }
      if (expectedClaimEpoch != null &&
          job.claimEpoch != expectedClaimEpoch) {
        return false;
      }

      job
        ..status = toStatus
        ..epoch = job.epoch + 1
        ..updatedAt = DateTime.now();
      if (clearOwnership) {
        job
          ..activeWorkerId = null
          ..activeProcessInstanceId = null
          ..claimedAt = null;
      }
      if (workManagerEnqueuePending != null) {
        job.workManagerEnqueuePending = workManagerEnqueuePending;
      }
      if (serverId != null) job.serverId = serverId;
      if (sourceTrackId != null) job.sourceTrackId = sourceTrackId;
      if (partialPath != null) job.partialPath = partialPath;
      if (destinationPath != null) job.destinationPath = destinationPath;
      if (downloadedBytes != null) job.downloadedBytes = downloadedBytes;
      if (expectedBytes != null) job.expectedBytes = expectedBytes;
      if (etag != null) job.etag = etag;
      if (lastModified != null) job.lastModified = lastModified;
      if (retryCount != null) job.retryCount = retryCount;
      if (clearNextRetryAt) {
        job.nextRetryAt = null;
      } else if (nextRetryAt != null) {
        job.nextRetryAt = nextRetryAt;
      }
      if (lastFailureClass != null) job.lastFailureClass = lastFailureClass;
      if (failureReason != null) job.failureReason = failureReason;

      await _isar.downloadJobs.put(job);
      return true;
    });
  }

  @override
  Future<DownloadJob?> claimForExecution(
    String jobId, {
    DateTime? now,
    String? workerId,
    String? processInstanceId,
    WorkerLivenessCheck? isWorkerLive,
    PoisonedJobCheck? isPoisoned,
  }) {
    final effectiveNow = now ?? DateTime.now();
    // Enforce all-or-nothing ownership identity: never partially populate
    // workerId and processInstanceId.
    if ((workerId == null) != (processInstanceId == null)) {
      return Future.value(null);
    }
    return _isar.writeTxn(() async {
      final job = await _isar.downloadJobs
          .where()
          .jobIdEqualTo(jobId)
          .findFirst();
      if (job == null) return null;
      if (isPoisoned?.call(jobId, job.partialPath) == true) {
        return null;
      }

      final isQueued = job.status == DownloadJobStatus.queued;
      final isDueRetry =
          job.status == DownloadJobStatus.retrying &&
          (job.nextRetryAt == null || !job.nextRetryAt!.isAfter(effectiveNow));
      final isInterruptedActive =
          job.status == DownloadJobStatus.downloading ||
          job.status == DownloadJobStatus.verifying;

      if (isInterruptedActive) {
        final deadProcess =
            processInstanceId != null &&
            job.activeProcessInstanceId != null &&
            job.activeProcessInstanceId != processInstanceId;
        final sameProcessDeadWorker =
            processInstanceId != null &&
            job.activeProcessInstanceId == processInstanceId &&
            job.activeWorkerId != null &&
            isWorkerLive != null &&
            !isWorkerLive(job.activeWorkerId);
        if (!deadProcess && !sameProcessDeadWorker) {
          return null;
        }
        // Reclaim stale ownership after process death or stopped worker.
        final actualBytes = _reconcilePartialBytes(job.partialPath);
        job.downloadedBytes = actualBytes;
        if (actualBytes == 0) {
          job.partialPath = null;
        }
      } else if (!isQueued && !isDueRetry) {
        return null;
      }

      final nextEpoch = job.epoch + 1;
      job
        ..status = DownloadJobStatus.downloading
        ..epoch = nextEpoch
        ..claimEpoch = nextEpoch
        ..activeWorkerId = workerId
        ..activeProcessInstanceId = processInstanceId
        ..claimedAt = effectiveNow
        ..nextRetryAt = null
        ..updatedAt = effectiveNow;
      if (isDueRetry) {
        job.retryCount = job.retryCount + 1;
      }
      await _isar.downloadJobs.put(job);
      return job;
    });
  }

  @override
  Future<bool> scheduleRetryHandoff(
    String jobId, {
    required int expectedEpoch,
    required TransferQuiescenceProof quiescence,
    required String expectedWorkerId,
    required int expectedClaimEpoch,
    required DateTime nextRetryAt,
    required String lastFailureClass,
    required String failureReason,
    bool setWorkManagerEnqueuePending = true,
  }) {
    if (!quiescence.isVerified ||
        quiescence.jobId != jobId ||
        quiescence.workerId != expectedWorkerId ||
        quiescence.claimEpoch != expectedClaimEpoch) {
      return Future.value(false);
    }
    return _isar.writeTxn(() async {
      final job = await _isar.downloadJobs
          .where()
          .jobIdEqualTo(jobId)
          .findFirst();
      if (job == null ||
          job.jobId != jobId ||
          job.epoch != expectedEpoch ||
          (job.status != DownloadJobStatus.downloading &&
              job.status != DownloadJobStatus.verifying)) {
        return false;
      }
      if (job.activeWorkerId != expectedWorkerId ||
          job.claimEpoch != expectedClaimEpoch) {
        return false;
      }

      job
        ..status = DownloadJobStatus.retrying
        ..nextRetryAt = nextRetryAt
        ..lastFailureClass = lastFailureClass
        ..failureReason = failureReason
        ..activeWorkerId = null
        ..activeProcessInstanceId = null
        ..claimedAt = null
        ..workManagerEnqueuePending = setWorkManagerEnqueuePending
        ..epoch = job.epoch + 1
        ..updatedAt = DateTime.now();
      await _isar.downloadJobs.put(job);
      quiescence.markConsumed();
      return true;
    });
  }

  @override
  Future<bool> markWorkManagerEnqueued(String jobId, {int? expectedEpoch}) {
    return _isar.writeTxn(() async {
      final job = await _isar.downloadJobs
          .where()
          .jobIdEqualTo(jobId)
          .findFirst();
      if (job == null) return false;
      if (expectedEpoch != null && job.epoch != expectedEpoch) return false;
      if (!job.workManagerEnqueuePending) return true;
      job
        ..workManagerEnqueuePending = false
        ..updatedAt = DateTime.now();
      await _isar.downloadJobs.put(job);
      return true;
    });
  }

  @override
  Future<int?> cancelJob(String jobId) {
    return _isar.writeTxn(() async {
      final job = await _isar.downloadJobs
          .where()
          .jobIdEqualTo(jobId)
          .findFirst();
      if (job == null) return null;
      if (job.status == DownloadJobStatus.completed ||
          job.status == DownloadJobStatus.reconcilingLibrary ||
          job.status == DownloadJobStatus.cancelled) {
        // Idempotent: repeated cancellation must not increment epoch or alter
        // activeWorkerId / cancelEpoch.
        return job.epoch;
      }
      final nextEpoch = job.epoch + 1;
      job
        ..status = DownloadJobStatus.cancelled
        ..nextRetryAt = null
        ..workManagerEnqueuePending = false
        ..epoch = nextEpoch
        ..cancelEpoch = nextEpoch
        ..updatedAt = DateTime.now();
      // Retain activeWorkerId / activeProcessInstanceId / claimedAt if a
      // worker owns the job so it can quiesce before cleanup.
      await _isar.downloadJobs.put(job);
      return job.epoch;
    });
  }

  @override
  Future<bool> finalizeCancellationCleanup(
    String jobId, {
    String? expectedWorkerId,
    required String currentProcessInstanceId,
    int? expectedCancelEpoch,
  }) {
    return _isar.writeTxn(() async {
      final job = await _isar.downloadJobs
          .where()
          .jobIdEqualTo(jobId)
          .findFirst();
      if (job == null || job.status != DownloadJobStatus.cancelled) {
        return false;
      }
      if (expectedCancelEpoch != null &&
          job.cancelEpoch != expectedCancelEpoch &&
          job.epoch != expectedCancelEpoch) {
        return false;
      }

      final isLiveWorkerAck =
          expectedWorkerId != null &&
          job.activeWorkerId == expectedWorkerId &&
          job.activeProcessInstanceId == currentProcessInstanceId;
      final isUnowned =
          expectedWorkerId == null &&
          job.activeWorkerId == null &&
          job.activeProcessInstanceId == null;
      final isDeadProcessRecovery =
          expectedWorkerId == null &&
          job.activeWorkerId != null &&
          job.activeProcessInstanceId != null &&
          job.activeProcessInstanceId != currentProcessInstanceId;

      if (!isLiveWorkerAck && !isUnowned && !isDeadProcessRecovery) {
        return false;
      }

      job
        ..activeWorkerId = null
        ..activeProcessInstanceId = null
        ..claimedAt = null
        ..partialPath = null
        ..downloadedBytes = 0
        ..epoch = job.epoch + 1
        ..updatedAt = DateTime.now();
      await _isar.downloadJobs.put(job);
      return true;
    });
  }

  @override
  Future<bool> reserveDestination({
    required String jobId,
    required String canonicalDestKey,
    required String displayDestPath,
    required int expectedEpoch,
    String? workerId,
    String? processInstanceId,
  }) {
    return _isar.writeTxn(() async {
      final job = await _isar.downloadJobs
          .where()
          .jobIdEqualTo(jobId)
          .findFirst();
      if (job == null ||
          job.epoch != expectedEpoch ||
          job.status == DownloadJobStatus.cancelled ||
          job.status == DownloadJobStatus.completed) {
        return false;
      }
      if (workerId != null && job.activeWorkerId != workerId) {
        return false;
      }

      final existingRes = await _isar.destinationReservations
          .where()
          .canonicalDestKeyEqualTo(canonicalDestKey)
          .findFirst();
      if (existingRes != null && existingRes.jobId != jobId) {
        return false;
      }

      final now = DateTime.now();
      final reservation = existingRes ?? DestinationReservation()
        ..canonicalDestKey = canonicalDestKey
        ..createdAt = now;
      reservation
        ..displayDestPath = displayDestPath
        ..jobId = jobId
        ..ownerWorkerId = workerId ?? job.activeWorkerId
        ..ownerProcessInstanceId =
            processInstanceId ?? job.activeProcessInstanceId
        ..ownerClaimEpoch = job.claimEpoch
        ..status = 'reserved'
        ..updatedAt = now;
      await _isar.destinationReservations.put(reservation);

      job
        ..status = DownloadJobStatus.reconcilingLibrary
        ..destinationPath = displayDestPath
        ..epoch = job.epoch + 1
        ..updatedAt = now;
      await _isar.downloadJobs.put(job);
      return true;
    });
  }

  @override
  Future<bool> completeLibraryReconciliation(
    String jobId, {
    required int expectedEpoch,
    required Song song,
    String? expectedWorkerId,
    int? expectedClaimEpoch,
    String? canonicalDestKey,
    bool allowReservationFreeCompletion = false,
    Future<void> Function()? syncCatalogInTxn,
  }) {
    if (canonicalDestKey == null && !allowReservationFreeCompletion) {
      return Future.value(false);
    }
    if (canonicalDestKey != null &&
        (expectedWorkerId == null || expectedClaimEpoch == null)) {
      return Future.value(false);
    }
    return _isar.writeTxn(() async {
      final job = await _isar.downloadJobs
          .where()
          .jobIdEqualTo(jobId)
          .findFirst();
      if (job == null ||
          job.jobId != jobId ||
          job.epoch != expectedEpoch ||
          job.status == DownloadJobStatus.cancelled) {
        return false;
      }
      if (expectedWorkerId != null && job.activeWorkerId != expectedWorkerId) {
        return false;
      }
      if (expectedClaimEpoch != null &&
          job.claimEpoch != expectedClaimEpoch) {
        return false;
      }

      DestinationReservation? matchedRes;
      if (canonicalDestKey != null) {
        final existingRes = await _isar.destinationReservations
            .where()
            .canonicalDestKeyEqualTo(canonicalDestKey)
            .findFirst();
        if (existingRes == null) {
          return false;
        }
        if (existingRes.jobId != jobId ||
            existingRes.canonicalDestKey != canonicalDestKey) {
          return false;
        }
        if (existingRes.ownerWorkerId != expectedWorkerId) {
          return false;
        }
        if (existingRes.ownerClaimEpoch != expectedClaimEpoch) {
          return false;
        }
        matchedRes = existingRes;
      }

      final existingSong = await _isar.songs
          .where()
          .pathEqualTo(song.path)
          .findFirst();
      if (existingSong != null) {
        song.id = existingSong.id;
      }
      await _isar.songs.put(song);
      if (syncCatalogInTxn != null) {
        await syncCatalogInTxn();
      }

      job
        ..status = DownloadJobStatus.completed
        ..partialPath = null
        ..activeWorkerId = null
        ..activeProcessInstanceId = null
        ..claimedAt = null
        ..epoch = job.epoch + 1
        ..updatedAt = DateTime.now();
      await _isar.downloadJobs.put(job);

      if (matchedRes != null) {
        await _isar.destinationReservations.delete(matchedRes.id);
      }
      return true;
    });
  }

  @override
  Future<bool> releaseDestinationReservation({
    required String canonicalDestKey,
    required String jobId,
    required String expectedWorkerId,
    required int expectedClaimEpoch,
  }) {
    return _isar.writeTxn(() async {
      final existingRes = await _isar.destinationReservations
          .where()
          .canonicalDestKeyEqualTo(canonicalDestKey)
          .findFirst();
      if (existingRes == null) return false;
      if (existingRes.jobId != jobId) return false;
      if (existingRes.ownerWorkerId != expectedWorkerId) return false;
      if (existingRes.ownerClaimEpoch != expectedClaimEpoch) return false;

      final job = await _isar.downloadJobs
          .where()
          .jobIdEqualTo(jobId)
          .findFirst();
      if (job != null &&
          job.status != DownloadJobStatus.completed &&
          (job.activeWorkerId != expectedWorkerId ||
              job.claimEpoch != expectedClaimEpoch)) {
        return false;
      }
      return _isar.destinationReservations.delete(existingRes.id);
    });
  }

  @override
  Future<bool> releaseDestinationReservationForRecovery({
    required String canonicalDestKey,
    required String jobId,
    required String currentProcessInstanceId,
    bool allowDestExists = false,
  }) {
    return _isar.writeTxn(() async {
      final existingRes = await _isar.destinationReservations
          .where()
          .canonicalDestKeyEqualTo(canonicalDestKey)
          .findFirst();
      if (existingRes == null) return true;
      if (existingRes.jobId != jobId) return false;

      final job = await _isar.downloadJobs
          .where()
          .jobIdEqualTo(jobId)
          .findFirst();
      if (job != null && job.status != DownloadJobStatus.completed) {
        final ownedInCurrentProcess =
            job.activeWorkerId != null &&
            job.activeProcessInstanceId == currentProcessInstanceId;
        if (ownedInCurrentProcess) return false;

        final destExists = File(existingRes.displayDestPath).existsSync();
        if (destExists && !allowDestExists) {
          return false;
        }
      }
      return _isar.destinationReservations.delete(existingRes.id);
    });
  }

  @override
  Future<DestinationReservation?> getDestinationReservation(
    String canonicalDestKey,
  ) {
    return _isar.destinationReservations
        .where()
        .canonicalDestKeyEqualTo(canonicalDestKey)
        .findFirst();
  }

  @override
  Future<DestinationReservation?> getDestinationReservationByJobId(
    String jobId,
  ) {
    return _isar.destinationReservations
        .where()
        .jobIdEqualTo(jobId)
        .findFirst();
  }

  @override
  Future<List<DownloadJob>> recoverInterruptedJobs({
    String? currentProcessInstanceId,
    WorkerLivenessCheck? isWorkerLive,
    JobLockTryAcquire? tryAcquireJobLock,
    JobLockRelease? releaseJobLock,
    bool allowUnlockedDesktopRecovery = false,
  }) async {
    final hasLocks = tryAcquireJobLock != null && releaseJobLock != null;
    if (!hasLocks &&
        (currentProcessInstanceId != null || !allowUnlockedDesktopRecovery)) {
      throw ArgumentError(
        'Android/locked recovery requires both tryAcquireJobLock and releaseJobLock',
      );
    }
    final candidates = await _isar.downloadJobs
        .filter()
        .statusEqualTo(DownloadJobStatus.queued)
        .or()
        .statusEqualTo(DownloadJobStatus.downloading)
        .or()
        .statusEqualTo(DownloadJobStatus.verifying)
        .or()
        .statusEqualTo(DownloadJobStatus.reconcilingLibrary)
        .or()
        .statusEqualTo(DownloadJobStatus.retrying)
        .sortByCreatedAt()
        .findAll();

    final result = <DownloadJob>[];
    for (final candidate in candidates) {
      var acquired = false;
      if (tryAcquireJobLock != null) {
        acquired = await tryAcquireJobLock(
          candidate.jobId,
          candidate.partialPath,
        );
        if (!acquired) continue;
      }
      try {
        final recoveredJob = await _isar.writeTxn(() async {
          final job = await _isar.downloadJobs
              .where()
              .jobIdEqualTo(candidate.jobId)
              .findFirst();
          if (job == null ||
              !DownloadJobStatus.activeOrPending.contains(job.status)) {
            return null;
          }

          final hasMalformedOwnership =
              ((job.activeWorkerId == null) !=
                  (job.activeProcessInstanceId == null)) ||
              (job.activeWorkerId != null && job.claimedAt == null);
          final workerLiveInProcess =
              job.activeWorkerId != null &&
              (isWorkerLive?.call(job.activeWorkerId) ?? false) &&
              (job.activeProcessInstanceId == null ||
                  currentProcessInstanceId == null ||
                  job.activeProcessInstanceId == currentProcessInstanceId);

          if (workerLiveInProcess) {
            return null;
          }

          final now = DateTime.now();
          if (job.status == DownloadJobStatus.reconcilingLibrary) {
            final destExists =
                job.destinationPath != null &&
                job.destinationPath!.isNotEmpty &&
                File(job.destinationPath!).existsSync();
            final partialExists =
                job.partialPath != null &&
                job.partialPath!.isNotEmpty &&
                File(job.partialPath!).existsSync();
            if (destExists) {
              job
                ..partialPath = null
                ..epoch = job.epoch + 1
                ..updatedAt = now;
            } else if (partialExists) {
              job
                ..epoch = job.epoch + 1
                ..updatedAt = now;
            } else {
              job
                ..downloadedBytes = 0
                ..partialPath = null
                ..destinationPath = null
                ..activeWorkerId = null
                ..activeProcessInstanceId = null
                ..claimedAt = null
                ..status = DownloadJobStatus.queued
                ..epoch = job.epoch + 1
                ..updatedAt = now;
            }
            await _isar.downloadJobs.put(job);
            return job;
          }

          final actualBytes = _reconcilePartialBytes(job.partialPath);
          if (job.status == DownloadJobStatus.retrying &&
              !hasMalformedOwnership) {
            job
              ..downloadedBytes = actualBytes
              ..epoch = job.epoch + 1
              ..updatedAt = now;
            if (actualBytes == 0) {
              job.partialPath = null;
            }
            await _isar.downloadJobs.put(job);
            return job;
          }

          final needsReset =
              hasMalformedOwnership ||
              job.status == DownloadJobStatus.downloading ||
              job.status == DownloadJobStatus.verifying;
          if (needsReset || job.downloadedBytes != actualBytes) {
            job
              ..downloadedBytes = actualBytes
              ..status = DownloadJobStatus.queued
              ..activeWorkerId = null
              ..activeProcessInstanceId = null
              ..claimedAt = null
              ..epoch = job.epoch + 1
              ..updatedAt = now;
            if (actualBytes == 0) {
              job.partialPath = null;
            }
            await _isar.downloadJobs.put(job);
          }
          return job;
        });
        if (recoveredJob != null) {
          result.add(recoveredJob);
        }
      } finally {
        if (acquired && releaseJobLock != null) {
          await releaseJobLock(candidate.jobId, candidate.partialPath);
        }
      }
    }
    return result;
  }

  @override
  Future<int> cleanupOrphanPartials(Directory downloadDir) async {
    if (!await downloadDir.exists()) return 0;

    final activeJobs = await _isar.downloadJobs
        .filter()
        .statusEqualTo(DownloadJobStatus.queued)
        .or()
        .statusEqualTo(DownloadJobStatus.downloading)
        .or()
        .statusEqualTo(DownloadJobStatus.verifying)
        .or()
        .statusEqualTo(DownloadJobStatus.reconcilingLibrary)
        .or()
        .statusEqualTo(DownloadJobStatus.retrying)
        .findAll();

    final protectedPaths = <String>{
      for (final j in activeJobs)
        if (j.partialPath != null && j.partialPath!.isNotEmpty)
          p.canonicalize(j.partialPath!),
    };
    final unwindingCancelled = await _isar.downloadJobs
        .filter()
        .statusEqualTo(DownloadJobStatus.cancelled)
        .findAll();
    for (final j in unwindingCancelled) {
      if (j.activeWorkerId != null &&
          j.partialPath != null &&
          j.partialPath!.isNotEmpty) {
        protectedPaths.add(p.canonicalize(j.partialPath!));
      }
    }

    var deleted = 0;
    await for (final entity in downloadDir.list(followLinks: false)) {
      if (entity is! File) continue;
      if (!DownloadJobStore.isSafePartialPath(entity.path, downloadDir)) {
        continue;
      }
      final canonical = p.canonicalize(entity.path);
      if (protectedPaths.contains(canonical)) continue;
      try {
        await entity.delete();
        deleted++;
      } catch (_) {}
    }
    return deleted;
  }

  static int _reconcilePartialBytes(String? partialPath) {
    if (partialPath == null || partialPath.isEmpty) return 0;
    final f = File(partialPath);
    if (!f.existsSync()) return 0;
    try {
      return f.lengthSync();
    } catch (_) {
      return 0;
    }
  }
}

/// In-memory [DownloadJobStore] for deterministic unit tests without requiring
/// native Isar binaries on desktop CI/test hosts.
class InMemoryDownloadJobStore implements DownloadJobStore {
  final Map<String, DownloadJob> _jobs = {};
  final Map<String, DestinationReservation> _reservations = {};
  int _nextId = 1;

  @override
  Future<DownloadJob?> getByJobId(String jobId) async {
    final j = _jobs[jobId];
    return j == null ? null : _clone(j);
  }

  @override
  Future<({DownloadJob job, bool created})> enqueueIfAbsent({
    required String jobId,
    required String providerId,
    required String serverId,
    required String sourceTrackId,
    required String requestId,
    required String title,
    String? artist,
    String? album,
    int? durationMs,
    int? year,
    String? thumbnail,
    String? isrc,
    String preferredFormat = 'flac',
  }) async {
    final now = DateTime.now();
    final existing = _jobs[jobId];
    if (existing != null) {
      if (DownloadJobStatus.activeOrPending.contains(existing.status)) {
        return (job: _clone(existing), created: false);
      }
      existing
        ..providerId = providerId
        ..serverId = serverId
        ..sourceTrackId = sourceTrackId
        ..requestId = requestId
        ..title = title
        ..artist = artist
        ..album = album
        ..durationMs = durationMs
        ..year = year
        ..thumbnail = thumbnail
        ..isrc = isrc
        ..preferredFormat = preferredFormat
        ..partialPath = null
        ..destinationPath = null
        ..downloadedBytes = 0
        ..expectedBytes = null
        ..etag = null
        ..lastModified = null
        ..activeWorkerId = null
        ..activeProcessInstanceId = null
        ..claimedAt = null
        ..claimEpoch = null
        ..cancelEpoch = null
        ..workManagerEnqueuePending = false
        ..retryCount = 0
        ..nextRetryAt = null
        ..lastFailureClass = null
        ..failureReason = null
        ..status = DownloadJobStatus.queued
        ..epoch = existing.epoch + 1
        ..updatedAt = now;
      return (job: _clone(existing), created: true);
    }

    final job = DownloadJob()
      ..id = _nextId++
      ..jobId = jobId
      ..providerId = providerId
      ..serverId = serverId
      ..sourceTrackId = sourceTrackId
      ..requestId = requestId
      ..title = title
      ..artist = artist
      ..album = album
      ..durationMs = durationMs
      ..year = year
      ..thumbnail = thumbnail
      ..isrc = isrc
      ..preferredFormat = preferredFormat
      ..status = DownloadJobStatus.queued
      ..epoch = 1
      ..createdAt = now
      ..updatedAt = now;
    _jobs[jobId] = job;
    return (job: _clone(job), created: true);
  }

  @override
  Future<bool> transitionState(
    String jobId, {
    required int expectedEpoch,
    required String toStatus,
    String? expectedWorkerId,
    int? expectedClaimEpoch,
    bool clearOwnership = false,
    bool? workManagerEnqueuePending,
    String? serverId,
    String? sourceTrackId,
    String? partialPath,
    String? destinationPath,
    int? downloadedBytes,
    int? expectedBytes,
    String? etag,
    String? lastModified,
    int? retryCount,
    DateTime? nextRetryAt,
    bool clearNextRetryAt = false,
    String? lastFailureClass,
    String? failureReason,
  }) async {
    final job = _jobs[jobId];
    if (job == null ||
        job.epoch != expectedEpoch ||
        job.status == DownloadJobStatus.cancelled) {
      return false;
    }
    if (expectedWorkerId != null && job.activeWorkerId != expectedWorkerId) {
      return false;
    }
    if (expectedClaimEpoch != null && job.claimEpoch != expectedClaimEpoch) {
      return false;
    }

    job
      ..status = toStatus
      ..epoch = job.epoch + 1
      ..updatedAt = DateTime.now();
    if (clearOwnership) {
      job
        ..activeWorkerId = null
        ..activeProcessInstanceId = null
        ..claimedAt = null;
    }
    if (workManagerEnqueuePending != null) {
      job.workManagerEnqueuePending = workManagerEnqueuePending;
    }
    if (serverId != null) job.serverId = serverId;
    if (sourceTrackId != null) job.sourceTrackId = sourceTrackId;
    if (partialPath != null) job.partialPath = partialPath;
    if (destinationPath != null) job.destinationPath = destinationPath;
    if (downloadedBytes != null) job.downloadedBytes = downloadedBytes;
    if (expectedBytes != null) job.expectedBytes = expectedBytes;
    if (etag != null) job.etag = etag;
    if (lastModified != null) job.lastModified = lastModified;
    if (retryCount != null) job.retryCount = retryCount;
    if (clearNextRetryAt) {
      job.nextRetryAt = null;
    } else if (nextRetryAt != null) {
      job.nextRetryAt = nextRetryAt;
    }
    if (lastFailureClass != null) job.lastFailureClass = lastFailureClass;
    if (failureReason != null) job.failureReason = failureReason;
    return true;
  }

  @override
  Future<DownloadJob?> claimForExecution(
    String jobId, {
    DateTime? now,
    String? workerId,
    String? processInstanceId,
    WorkerLivenessCheck? isWorkerLive,
    PoisonedJobCheck? isPoisoned,
  }) async {
    final effectiveNow = now ?? DateTime.now();
    if ((workerId == null) != (processInstanceId == null)) {
      return null;
    }
    final job = _jobs[jobId];
    if (job == null) return null;
    if (isPoisoned?.call(jobId, job.partialPath) == true) return null;

    final isQueued = job.status == DownloadJobStatus.queued;
    final isDueRetry =
        job.status == DownloadJobStatus.retrying &&
        (job.nextRetryAt == null || !job.nextRetryAt!.isAfter(effectiveNow));
    final isInterruptedActive =
        job.status == DownloadJobStatus.downloading ||
        job.status == DownloadJobStatus.verifying;

    if (isInterruptedActive) {
      final deadProcess =
          processInstanceId != null &&
          job.activeProcessInstanceId != null &&
          job.activeProcessInstanceId != processInstanceId;
      final sameProcessDeadWorker =
          processInstanceId != null &&
          job.activeProcessInstanceId == processInstanceId &&
          job.activeWorkerId != null &&
          isWorkerLive != null &&
          !isWorkerLive(job.activeWorkerId);
      if (!deadProcess && !sameProcessDeadWorker) {
        return null;
      }
      final actualBytes = IsarDownloadJobStore._reconcilePartialBytes(
        job.partialPath,
      );
      job.downloadedBytes = actualBytes;
      if (actualBytes == 0) {
        job.partialPath = null;
      }
    } else if (!isQueued && !isDueRetry) {
      return null;
    }

    final nextEpoch = job.epoch + 1;
    job
      ..status = DownloadJobStatus.downloading
      ..epoch = nextEpoch
      ..claimEpoch = nextEpoch
      ..activeWorkerId = workerId
      ..activeProcessInstanceId = processInstanceId
      ..claimedAt = effectiveNow
      ..nextRetryAt = null
      ..updatedAt = effectiveNow;
    if (isDueRetry) {
      job.retryCount = job.retryCount + 1;
    }
    return _clone(job);
  }

  @override
  Future<bool> scheduleRetryHandoff(
    String jobId, {
    required int expectedEpoch,
    required TransferQuiescenceProof quiescence,
    required String expectedWorkerId,
    required int expectedClaimEpoch,
    required DateTime nextRetryAt,
    required String lastFailureClass,
    required String failureReason,
    bool setWorkManagerEnqueuePending = true,
  }) async {
    if (!quiescence.isVerified ||
        quiescence.jobId != jobId ||
        quiescence.workerId != expectedWorkerId ||
        quiescence.claimEpoch != expectedClaimEpoch) {
      return false;
    }
    final job = _jobs[jobId];
    if (job == null ||
        job.jobId != jobId ||
        job.epoch != expectedEpoch ||
        (job.status != DownloadJobStatus.downloading &&
            job.status != DownloadJobStatus.verifying)) {
      return false;
    }
    if (job.activeWorkerId != expectedWorkerId ||
        job.claimEpoch != expectedClaimEpoch) {
      return false;
    }
    job
      ..status = DownloadJobStatus.retrying
      ..nextRetryAt = nextRetryAt
      ..lastFailureClass = lastFailureClass
      ..failureReason = failureReason
      ..activeWorkerId = null
      ..activeProcessInstanceId = null
      ..claimedAt = null
      ..workManagerEnqueuePending = setWorkManagerEnqueuePending
      ..epoch = job.epoch + 1
      ..updatedAt = DateTime.now();
    quiescence.markConsumed();
    return true;
  }

  @override
  Future<bool> markWorkManagerEnqueued(String jobId, {int? expectedEpoch}) async {
    final job = _jobs[jobId];
    if (job == null) return false;
    if (expectedEpoch != null && job.epoch != expectedEpoch) return false;
    if (!job.workManagerEnqueuePending) return true;
    job
      ..workManagerEnqueuePending = false
      ..updatedAt = DateTime.now();
    return true;
  }

  @override
  Future<int?> cancelJob(String jobId) async {
    final job = _jobs[jobId];
    if (job == null) return null;
    if (job.status == DownloadJobStatus.completed ||
        job.status == DownloadJobStatus.reconcilingLibrary ||
        job.status == DownloadJobStatus.cancelled) {
      return job.epoch;
    }
    final nextEpoch = job.epoch + 1;
    job
      ..status = DownloadJobStatus.cancelled
      ..nextRetryAt = null
      ..workManagerEnqueuePending = false
      ..epoch = nextEpoch
      ..cancelEpoch = nextEpoch
      ..updatedAt = DateTime.now();
    return job.epoch;
  }

  @override
  Future<bool> finalizeCancellationCleanup(
    String jobId, {
    String? expectedWorkerId,
    required String currentProcessInstanceId,
    int? expectedCancelEpoch,
  }) async {
    final job = _jobs[jobId];
    if (job == null || job.status != DownloadJobStatus.cancelled) return false;
    if (expectedCancelEpoch != null &&
        job.cancelEpoch != expectedCancelEpoch &&
        job.epoch != expectedCancelEpoch) {
      return false;
    }
    final isLiveWorkerAck =
        expectedWorkerId != null &&
        job.activeWorkerId == expectedWorkerId &&
        job.activeProcessInstanceId == currentProcessInstanceId;
    final isUnowned =
        expectedWorkerId == null &&
        job.activeWorkerId == null &&
        job.activeProcessInstanceId == null;
    final isDeadProcessRecovery =
        expectedWorkerId == null &&
        job.activeWorkerId != null &&
        job.activeProcessInstanceId != null &&
        job.activeProcessInstanceId != currentProcessInstanceId;
    if (!isLiveWorkerAck && !isUnowned && !isDeadProcessRecovery) {
      return false;
    }
    job
      ..activeWorkerId = null
      ..activeProcessInstanceId = null
      ..claimedAt = null
      ..partialPath = null
      ..downloadedBytes = 0
      ..epoch = job.epoch + 1
      ..updatedAt = DateTime.now();
    return true;
  }

  @override
  Future<bool> reserveDestination({
    required String jobId,
    required String canonicalDestKey,
    required String displayDestPath,
    required int expectedEpoch,
    String? workerId,
    String? processInstanceId,
  }) async {
    final job = _jobs[jobId];
    if (job == null ||
        job.epoch != expectedEpoch ||
        job.status == DownloadJobStatus.cancelled ||
        job.status == DownloadJobStatus.completed) {
      return false;
    }
    if (workerId != null && job.activeWorkerId != workerId) return false;
    final existingRes = _reservations[canonicalDestKey];
    if (existingRes != null && existingRes.jobId != jobId) return false;
    final now = DateTime.now();
    final res = existingRes ?? DestinationReservation()
      ..canonicalDestKey = canonicalDestKey
      ..createdAt = now;
    res
      ..displayDestPath = displayDestPath
      ..jobId = jobId
      ..ownerWorkerId = workerId ?? job.activeWorkerId
      ..ownerProcessInstanceId =
          processInstanceId ?? job.activeProcessInstanceId
      ..ownerClaimEpoch = job.claimEpoch
      ..status = 'reserved'
      ..updatedAt = now;
    _reservations[canonicalDestKey] = res;
    job
      ..status = DownloadJobStatus.reconcilingLibrary
      ..destinationPath = displayDestPath
      ..epoch = job.epoch + 1
      ..updatedAt = now;
    return true;
  }

  @override
  Future<bool> completeLibraryReconciliation(
    String jobId, {
    required int expectedEpoch,
    required Song song,
    String? expectedWorkerId,
    int? expectedClaimEpoch,
    String? canonicalDestKey,
    bool allowReservationFreeCompletion = false,
    Future<void> Function()? syncCatalogInTxn,
  }) async {
    if (canonicalDestKey == null && !allowReservationFreeCompletion) {
      return false;
    }
    if (canonicalDestKey != null &&
        (expectedWorkerId == null || expectedClaimEpoch == null)) {
      return false;
    }
    final job = _jobs[jobId];
    if (job == null ||
        job.jobId != jobId ||
        job.epoch != expectedEpoch ||
        job.status == DownloadJobStatus.cancelled) {
      return false;
    }
    if (expectedWorkerId != null && job.activeWorkerId != expectedWorkerId) {
      return false;
    }
    if (expectedClaimEpoch != null && job.claimEpoch != expectedClaimEpoch) {
      return false;
    }
    DestinationReservation? matchedRes;
    if (canonicalDestKey != null) {
      final res = _reservations[canonicalDestKey];
      if (res == null) return false;
      if (res.jobId != jobId || res.canonicalDestKey != canonicalDestKey) {
        return false;
      }
      if (res.ownerWorkerId != expectedWorkerId) {
        return false;
      }
      if (res.ownerClaimEpoch != expectedClaimEpoch) {
        return false;
      }
      matchedRes = res;
    }
    job
      ..status = DownloadJobStatus.completed
      ..partialPath = null
      ..activeWorkerId = null
      ..activeProcessInstanceId = null
      ..claimedAt = null
      ..epoch = job.epoch + 1
      ..updatedAt = DateTime.now();
    if (matchedRes != null && canonicalDestKey != null) {
      _reservations.remove(canonicalDestKey);
    }
    return true;
  }

  @override
  Future<bool> releaseDestinationReservation({
    required String canonicalDestKey,
    required String jobId,
    required String expectedWorkerId,
    required int expectedClaimEpoch,
  }) async {
    final existingRes = _reservations[canonicalDestKey];
    if (existingRes == null) return false;
    if (existingRes.jobId != jobId) return false;
    if (existingRes.ownerWorkerId != expectedWorkerId) return false;
    if (existingRes.ownerClaimEpoch != expectedClaimEpoch) return false;
    final job = _jobs[jobId];
    if (job != null &&
        job.status != DownloadJobStatus.completed &&
        (job.activeWorkerId != expectedWorkerId ||
            job.claimEpoch != expectedClaimEpoch)) {
      return false;
    }
    _reservations.remove(canonicalDestKey);
    return true;
  }

  @override
  Future<bool> releaseDestinationReservationForRecovery({
    required String canonicalDestKey,
    required String jobId,
    required String currentProcessInstanceId,
    bool allowDestExists = false,
  }) async {
    final existingRes = _reservations[canonicalDestKey];
    if (existingRes == null) return true;
    if (existingRes.jobId != jobId) return false;
    final job = _jobs[jobId];
    if (job != null && job.status != DownloadJobStatus.completed) {
      final ownedInCurrentProcess =
          job.activeWorkerId != null &&
          job.activeProcessInstanceId == currentProcessInstanceId;
      if (ownedInCurrentProcess) return false;
      final destExists = File(existingRes.displayDestPath).existsSync();
      if (destExists && !allowDestExists) return false;
    }
    _reservations.remove(canonicalDestKey);
    return true;
  }

  @override
  Future<DestinationReservation?> getDestinationReservation(
    String canonicalDestKey,
  ) async {
    return _reservations[canonicalDestKey];
  }

  @override
  Future<DestinationReservation?> getDestinationReservationByJobId(
    String jobId,
  ) async {
    for (final res in _reservations.values) {
      if (res.jobId == jobId) return res;
    }
    return null;
  }

  @override
  Future<List<DownloadJob>> recoverInterruptedJobs({
    String? currentProcessInstanceId,
    WorkerLivenessCheck? isWorkerLive,
    JobLockTryAcquire? tryAcquireJobLock,
    JobLockRelease? releaseJobLock,
    bool allowUnlockedDesktopRecovery = false,
  }) async {
    final hasLocks = tryAcquireJobLock != null && releaseJobLock != null;
    if (!hasLocks &&
        (currentProcessInstanceId != null || !allowUnlockedDesktopRecovery)) {
      throw ArgumentError(
        'Android/locked recovery requires both tryAcquireJobLock and releaseJobLock',
      );
    }
    final candidates =
        _jobs.values
            .where((j) => DownloadJobStatus.activeOrPending.contains(j.status))
            .toList()
          ..sort((a, b) => a.createdAt.compareTo(b.createdAt));

    final now = DateTime.now();
    final recovered = <DownloadJob>[];
    for (final job in candidates) {
      var acquired = false;
      if (tryAcquireJobLock != null) {
        acquired = await tryAcquireJobLock(job.jobId, job.partialPath);
        if (!acquired) continue;
      }
      try {
        final hasMalformedOwnership =
            ((job.activeWorkerId == null) !=
                (job.activeProcessInstanceId == null)) ||
            (job.activeWorkerId != null && job.claimedAt == null);
        final ownerLive =
            job.activeWorkerId != null &&
            (isWorkerLive?.call(job.activeWorkerId) ?? false) &&
            (job.activeProcessInstanceId == null ||
                currentProcessInstanceId == null ||
                job.activeProcessInstanceId == currentProcessInstanceId);

        if (ownerLive) continue;

        if (job.status == DownloadJobStatus.reconcilingLibrary) {
          final destExists =
              job.destinationPath != null &&
              job.destinationPath!.isNotEmpty &&
              File(job.destinationPath!).existsSync();
          final partialExists =
              job.partialPath != null &&
              job.partialPath!.isNotEmpty &&
              File(job.partialPath!).existsSync();
          if (destExists) {
            job
              ..partialPath = null
              ..epoch = job.epoch + 1
              ..updatedAt = now;
          } else if (partialExists) {
            job
              ..epoch = job.epoch + 1
              ..updatedAt = now;
          } else {
            job
              ..downloadedBytes = 0
              ..partialPath = null
              ..destinationPath = null
              ..activeWorkerId = null
              ..activeProcessInstanceId = null
              ..claimedAt = null
              ..status = DownloadJobStatus.queued
              ..epoch = job.epoch + 1
              ..updatedAt = now;
          }
          recovered.add(job);
          continue;
        }

        final actualBytes = IsarDownloadJobStore._reconcilePartialBytes(
          job.partialPath,
        );
        if (job.status == DownloadJobStatus.retrying && !hasMalformedOwnership) {
          job
            ..downloadedBytes = actualBytes
            ..epoch = job.epoch + 1
            ..updatedAt = now;
          if (actualBytes == 0) {
            job.partialPath = null;
          }
          recovered.add(job);
          continue;
        }
        final needsReset =
            hasMalformedOwnership ||
            job.status == DownloadJobStatus.downloading ||
            job.status == DownloadJobStatus.verifying;
        if (needsReset || job.downloadedBytes != actualBytes) {
          job
            ..downloadedBytes = actualBytes
            ..status = DownloadJobStatus.queued
            ..activeWorkerId = null
            ..activeProcessInstanceId = null
            ..claimedAt = null
            ..epoch = job.epoch + 1
            ..updatedAt = now;
          if (actualBytes == 0) {
            job.partialPath = null;
          }
        }
        recovered.add(job);
      } finally {
        if (acquired && releaseJobLock != null) {
          await releaseJobLock(job.jobId, job.partialPath);
        }
      }
    }
    return recovered.map(_clone).toList();
  }

  @override
  Future<int> cleanupOrphanPartials(Directory downloadDir) async {
    if (!await downloadDir.exists()) return 0;

    final protectedPaths = <String>{
      for (final j in _jobs.values)
        if (DownloadJobStatus.activeOrPending.contains(j.status) &&
            j.partialPath != null &&
            j.partialPath!.isNotEmpty)
          p.canonicalize(j.partialPath!),
    };

    var deleted = 0;
    await for (final entity in downloadDir.list(followLinks: false)) {
      if (entity is! File) continue;
      if (!DownloadJobStore.isSafePartialPath(entity.path, downloadDir)) {
        continue;
      }
      final canonical = p.canonicalize(entity.path);
      if (protectedPaths.contains(canonical)) continue;
      try {
        await entity.delete();
        deleted++;
      } catch (_) {}
    }
    return deleted;
  }

  static DownloadJob _clone(DownloadJob src) => DownloadJob()
    ..id = src.id
    ..jobId = src.jobId
    ..providerId = src.providerId
    ..serverId = src.serverId
    ..sourceTrackId = src.sourceTrackId
    ..requestId = src.requestId
    ..title = src.title
    ..artist = src.artist
    ..album = src.album
    ..durationMs = src.durationMs
    ..year = src.year
    ..thumbnail = src.thumbnail
    ..isrc = src.isrc
    ..preferredFormat = src.preferredFormat
    ..partialPath = src.partialPath
    ..destinationPath = src.destinationPath
    ..downloadedBytes = src.downloadedBytes
    ..expectedBytes = src.expectedBytes
    ..etag = src.etag
    ..lastModified = src.lastModified
    ..status = src.status
    ..epoch = src.epoch
    ..activeWorkerId = src.activeWorkerId
    ..activeProcessInstanceId = src.activeProcessInstanceId
    ..claimedAt = src.claimedAt
    ..claimEpoch = src.claimEpoch
    ..cancelEpoch = src.cancelEpoch
    ..workManagerEnqueuePending = src.workManagerEnqueuePending
    ..retryCount = src.retryCount
    ..nextRetryAt = src.nextRetryAt
    ..lastFailureClass = src.lastFailureClass
    ..failureReason = src.failureReason
    ..createdAt = src.createdAt
    ..updatedAt = src.updatedAt;
}
