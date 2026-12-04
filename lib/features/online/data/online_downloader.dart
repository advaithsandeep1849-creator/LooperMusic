import 'dart:async';
import 'dart:io';
import 'dart:math' as math;
import 'dart:ui' as ui;

import 'package:flutter/foundation.dart' show visibleForTesting;
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:http/http.dart' as http;
import 'package:metadata_god/metadata_god.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';

import 'package:looper_player/core/services/storage/db_service.dart';
import 'package:looper_player/core/services/storage/local_json_store.dart';
import 'package:looper_player/core/utils/logger_helper.dart';
import 'package:looper_player/features/library/data/services/artist_catalog.dart';
import 'package:looper_player/features/library/data/scanner/scanner.dart';
import 'package:looper_player/features/online/data/innertube.dart';
import 'package:looper_player/features/online/data/online_playback.dart';
import 'package:looper_player/features/online/data/online_settings.dart';
import 'package:looper_player/features/online/data/download_job_store.dart';
import 'package:looper_player/features/online/data/flac_background_worker.dart';
import 'package:looper_player/features/online/data/flac_verifier.dart';
import 'package:looper_player/features/online/data/internet_archive_provider.dart';
import 'package:looper_player/features/online/data/open_subsonic_client.dart';
import 'package:looper_player/features/online/data/open_subsonic_provider.dart';
import 'package:looper_player/features/online/data/parsers.dart';
import 'package:looper_player/features/online/data/providers/youtube_music_provider.dart';
import 'package:looper_player/features/online/data/retry_policy.dart';
import 'package:looper_player/features/online/data/server_credentials_store.dart';
import 'package:looper_player/features/online/domain/audio_source_provider.dart';
import 'package:isar_community/isar.dart';

String sanitizeFileName(String input) {
  final cleaned = input.replaceAll(RegExp(r'[\\/:*?"<>|]'), '_').trim();
  if (cleaned.isEmpty || cleaned.replaceAll('_', '').trim().isEmpty) {
    return 'Unknown';
  }
  return cleaned;
}

String getTargetFileName(
  String artist,
  String title, {
  String extension = 'm4a',
}) {
  final cleanArtist = sanitizeFileName(
    artist.isEmpty ? 'Unknown Artist' : artist,
  );
  final cleanTitle = sanitizeFileName(title.isEmpty ? 'Unknown Title' : title);
  return '$cleanArtist - $cleanTitle.$extension';
}

File resolveUniqueFile(Directory dir, String baseName) {
  var file = File(p.join(dir.path, baseName));
  if (!file.existsSync()) return file;

  final ext = p.extension(baseName);
  final name = p.basenameWithoutExtension(baseName);
  var counter = 2;
  while (true) {
    file = File(p.join(dir.path, '$name ($counter)$ext'));
    if (!file.existsSync()) return file;
    counter++;
  }
}

extension SongToOnlineSong on Song {
  OnlineSong toOnlineSong() => OnlineSong(
    videoId: videoId ?? (path.startsWith('yt:') ? path.substring(3) : ''),
    title: title,
    artist: artist,
    album: album,
    durationMs: duration,
    thumbnail: artPath,
  );
}

enum DownloadStatus { queued, downloading, retrying, completed, failed }

class DownloadItem {
  const DownloadItem({
    required this.song,
    required this.status,
    this.progress = 0.0,
    this.error,
    this.retryCount = 0,
    this.nextRetryAt,
  });

  final OnlineSong song;
  final DownloadStatus status;
  final double progress;
  final String? error;
  final int retryCount;
  final DateTime? nextRetryAt;

  DownloadItem copyWith({
    DownloadStatus? status,
    double? progress,
    String? error,
    int? retryCount,
    DateTime? nextRetryAt,
    bool clearNextRetryAt = false,
  }) => DownloadItem(
    song: song,
    status: status ?? this.status,
    progress: progress ?? this.progress,
    error: error ?? this.error,
    retryCount: retryCount ?? this.retryCount,
    nextRetryAt: clearNextRetryAt ? null : (nextRetryAt ?? this.nextRetryAt),
  );
}

final downloadsProvider =
    NotifierProvider<DownloadsNotifier, Map<String, DownloadItem>>(
      DownloadsNotifier.new,
    );

class DownloadsNotifier extends Notifier<Map<String, DownloadItem>> {
  static const _maxConcurrent = 2;
  static const _tag = 'OnlineDownloader';

  final _queue = <String>[];
  final _active = <String>{};
  final _losslessEpochs = <String, int>{};
  final _losslessJobFlag = <String>{};
  final _retryTimers = <String, Timer>{};
  Timer? _androidSyncTimer;
  Future<List<DownloadJob>>? _startupRecoveryFuture;

  /// Retry and backoff policy for transient lossless transfer failures.
  @visibleForTesting
  static RetryPolicy retryPolicy = RetryPolicy();

  static final AudioSourceRegistry _defaultRegistry = AudioSourceRegistry([
    const YouTubeMusicProvider(),
    OpenSubsonicProvider(),
    InternetArchiveProvider(),
  ]);

  /// Active provider registry; includes [YouTubeMusicProvider],
  /// [OpenSubsonicProvider] (optional, when a server is configured), and
  /// [InternetArchiveProvider] (no-account public FLAC source).
  @visibleForTesting
  static AudioSourceRegistry providerRegistry = _defaultRegistry;

  /// Streaming FLAC container and frame verifier used before finalizing FLAC
  /// downloads.
  @visibleForTesting
  static FlacVerifier flacVerifier = FlacVerifier();

  /// Optional override for persistent [DownloadJobStore] in unit tests.
  @visibleForTesting
  static DownloadJobStore? jobStoreOverride;

  /// Optional override for download directory in unit tests.
  @visibleForTesting
  static Directory Function()? downloadDirectoryOverride;

  /// Optional override for Isar database in unit tests.
  @visibleForTesting
  static Isar Function()? isarOverride;

  /// Optional override for Song persistence in unit tests (e.g. simulating
  /// temporary Isar failures).
  @visibleForTesting
  static Future<void> Function(Isar isar, Song song)? upsertSongOverride;

  bool _lastRecoveryHadTransientFailure = false;

  static Isar get _isar => isarOverride?.call() ?? DbService.isar;

  static DownloadJobStore get _jobStore =>
      jobStoreOverride ?? IsarDownloadJobStore(_isar);

  @override
  Map<String, DownloadItem> build() {
    ref.onDispose(() {
      for (final timer in _retryTimers.values) {
        timer.cancel();
      }
      _retryTimers.clear();
    });
    return {};
  }

  Future<void> enqueue(OnlineSong song) async {
    final id = song.videoId;
    if (state.containsKey(id) &&
        (state[id]!.status == DownloadStatus.downloading ||
            state[id]!.status == DownloadStatus.queued)) {
      return;
    }

    final item = DownloadItem(song: song, status: DownloadStatus.queued);
    state = {...state, id: item};
    _queue.add(id);
    _pumpQueue();
  }

  /// Enqueues a lossless FLAC download via configured lossless providers
  /// ([OpenSubsonicProvider] when configured, or [InternetArchiveProvider]
  /// without an account) with crash-safe Isar persistence, without altering
  /// [enqueue] behavior.
  Future<void> enqueueLossless(
    OnlineSong song, {
    String? providerId,
    String? serverId,
    String? sourceTrackId,
    String? isrc,
  }) async {
    final activeServer = serverId == null
        ? await ServerCredentialsStore.instance.getActiveServer()
        : null;
    final effectiveProviderId =
        providerId ??
        (serverId != null || activeServer != null
            ? 'opensubsonic'
            : 'internet_archive');
    final effectiveServerId =
        serverId ??
        activeServer?.serverId ??
        (effectiveProviderId == 'internet_archive' ? 'archive.org' : 'default');
    final effectiveTrackId = sourceTrackId ?? song.videoId;
    final jobId = DownloadJobStore.buildJobId(
      providerId: effectiveProviderId,
      serverId: effectiveServerId,
      sourceTrackId: effectiveTrackId,
    );

    if (state.containsKey(jobId) &&
        (state[jobId]!.status == DownloadStatus.downloading ||
            state[jobId]!.status == DownloadStatus.queued ||
            state[jobId]!.status == DownloadStatus.retrying)) {
      return;
    }

    // Persist job BEFORE starting any network operation.
    final result = await _jobStore.enqueueIfAbsent(
      jobId: jobId,
      providerId: effectiveProviderId,
      serverId: effectiveServerId,
      sourceTrackId: effectiveTrackId,
      requestId: song.videoId,
      title: song.title,
      artist: song.artist,
      album: song.album,
      durationMs: song.durationMs,
      year: song.year,
      thumbnail: song.thumbnail,
      isrc: isrc,
      preferredFormat: 'flac',
    );
    if (!result.created) {
      return;
    }

    _losslessEpochs[jobId] = result.job.epoch;
    _losslessJobFlag.add(jobId);
    final item = DownloadItem(song: song, status: DownloadStatus.queued);
    state = {...state, jobId: item};

    // WorkManager is the sole Android execution owner for FLAC jobs.
    // The UI isolate must not independently execute Android FLAC downloads.
    if (Platform.isAndroid && jobStoreOverride == null) {
      await const MethodChannelFlacRuntimeClient().enqueueFlacWork(jobId);
      _ensureAndroidLosslessSyncTimer();
      return;
    }

    _queue.add(jobId);
    _pumpQueue();
  }

  /// Recovers interrupted persisted FLAC jobs after process restart and
  /// conservatively cleans up orphaned `.partial` files in the download folder.
  ///
  /// Concurrent calls share the same in-flight Future. If recovery fails with
  /// an exception or encounters a transient reconciliation error, the guard is
  /// cleared upon completion so a subsequent call in the same notifier
  /// lifecycle can safely retry.
  Future<List<DownloadJob>> recoverPersistedLosslessJobs() {
    final inFlight = _startupRecoveryFuture;
    if (inFlight != null) return inFlight;

    _lastRecoveryHadTransientFailure = false;
    late final Future<List<DownloadJob>> run;
    run = _recoverPersistedLosslessJobsInternal().then(
      (result) {
        if (_lastRecoveryHadTransientFailure &&
            identical(_startupRecoveryFuture, run)) {
          _startupRecoveryFuture = null;
        }
        return result;
      },
      onError: (Object e, StackTrace s) {
        if (identical(_startupRecoveryFuture, run)) {
          _startupRecoveryFuture = null;
        }
        Error.throwWithStackTrace(e, s);
      },
    );
    _startupRecoveryFuture = run;
    return run;
  }

  Future<List<DownloadJob>> _recoverPersistedLosslessJobsInternal() async {
    final isAndroidProd = Platform.isAndroid && jobStoreOverride == null;
    const runtimeClient = MethodChannelFlacRuntimeClient();
    final currentProcessInstanceId = isAndroidProd
        ? await runtimeClient.getProcessInstanceId()
        : null;
    final recovered = await _jobStore.recoverInterruptedJobs(
      currentProcessInstanceId: currentProcessInstanceId,
      isWorkerLive: isAndroidProd
          ? (workerId) => false
          : null,
      tryAcquireJobLock: isAndroidProd
          ? (jobId, partialPath) => runtimeClient.tryAcquireJobLock(
                jobId,
                partialPath: partialPath,
              )
          : null,
      releaseJobLock: isAndroidProd
          ? (jobId, _) => runtimeClient.releaseJobLock(jobId)
          : null,
      allowUnlockedDesktopRecovery: DownloadJobStore.isDesktopPlatform,
    );
    final dir = downloadDirectoryOverride != null
        ? downloadDirectoryOverride!()
        : await getDownloadDirectory();
    await _jobStore.cleanupOrphanPartials(dir);

    var queuedAny = false;
    var dueRetryCount = 0;
    final now = retryPolicy.clock();

    for (final job in recovered) {
      if (job.status == DownloadJobStatus.reconcilingLibrary) {
        final resolved = await _reconcileLibraryForJob(job);
        if (!resolved) {
          _lastRecoveryHadTransientFailure = true;
        }
        continue;
      }
      if (state.containsKey(job.jobId)) continue;
      _losslessEpochs[job.jobId] = job.epoch;
      _losslessJobFlag.add(job.jobId);
      final song = OnlineSong(
        videoId: job.requestId,
        title: job.title,
        artist: job.artist,
        album: job.album,
        durationMs: job.durationMs,
        thumbnail: job.thumbnail,
        year: job.year,
      );

      if (job.status == DownloadJobStatus.retrying) {
        final nextRetry = job.nextRetryAt;
        if (nextRetry == null || !nextRetry.isAfter(now)) {
          // Due retry: run the first immediately and stagger any additional
          // due retries to avoid a startup retry storm.
          if (dueRetryCount == 0) {
            state = {
              ...state,
              job.jobId: DownloadItem(
                song: song,
                status: DownloadStatus.queued,
                retryCount: job.retryCount,
                error: job.failureReason,
              ),
            };
            if (Platform.isAndroid && jobStoreOverride == null) {
              await const MethodChannelFlacRuntimeClient().enqueueFlacWork(
                job.jobId,
              );
            } else {
              _queue.add(job.jobId);
              queuedAny = true;
            }
          } else {
            final staggerDelay = retryPolicy.startupStaggerStep * dueRetryCount;
            final staggeredAt = now.add(staggerDelay);
            state = {
              ...state,
              job.jobId: DownloadItem(
                song: song,
                status: DownloadStatus.retrying,
                retryCount: job.retryCount,
                nextRetryAt: staggeredAt,
                error: job.failureReason,
              ),
            };
            if (isAndroidProd) {
              await const MethodChannelFlacRuntimeClient().enqueueFlacWork(
                job.jobId,
                initialDelayMs: staggerDelay.inMilliseconds,
                replaceExisting: false,
              );
            } else {
              _scheduleRetryTimer(job.jobId, job.epoch, staggerDelay);
            }
          }
          dueRetryCount++;
        } else {
          final delay = nextRetry.difference(now);
          state = {
            ...state,
            job.jobId: DownloadItem(
              song: song,
              status: DownloadStatus.retrying,
              retryCount: job.retryCount,
              nextRetryAt: nextRetry,
              error: job.failureReason,
            ),
          };
          if (isAndroidProd) {
            await const MethodChannelFlacRuntimeClient().enqueueFlacWork(
              job.jobId,
              initialDelayMs: delay.inMilliseconds,
              replaceExisting: false,
            );
          } else {
            _scheduleRetryTimer(job.jobId, job.epoch, delay);
          }
        }
        continue;
      }

      state = {
        ...state,
        job.jobId: DownloadItem(
          song: song,
          status: DownloadStatus.queued,
          retryCount: job.retryCount,
        ),
      };
      if (isAndroidProd) {
        await const MethodChannelFlacRuntimeClient().enqueueFlacWork(
          job.jobId,
        );
      } else {
        _queue.add(job.jobId);
        queuedAny = true;
      }
    }
    if (isAndroidProd && _losslessJobFlag.isNotEmpty) {
      _ensureAndroidLosslessSyncTimer();
    }
    if (queuedAny) {
      _pumpQueue();
    }
    return recovered;
  }

  void _scheduleRetryTimer(String id, int expectedEpoch, Duration delay) {
    _retryTimers.remove(id)?.cancel();
    final safeDelay = delay.isNegative ? Duration.zero : delay;
    _retryTimers[id] = Timer(safeDelay, () {
      _retryTimers.remove(id);
      final item = state[id];
      if (item == null ||
          item.status != DownloadStatus.retrying ||
          _active.contains(id) ||
          _losslessEpochs[id] != expectedEpoch) {
        return;
      }
      state = {
        ...state,
        id: item.copyWith(
          status: DownloadStatus.queued,
          clearNextRetryAt: true,
        ),
      };
      if (Platform.isAndroid && jobStoreOverride == null) {
        unawaited(const MethodChannelFlacRuntimeClient().enqueueFlacWork(id));
        return;
      }
      if (!_queue.contains(id)) {
        _queue.add(id);
      }
      _pumpQueue();
    });
  }

  /// Idempotently reconciles a verified FLAC with Isar's `Song` library when a
  /// previous run crashed or failed around rename or DB persistence.
  ///
  /// Returns `true` if the job reached a terminal state (`completed` or
  /// non-recoverable `failed`), or `false` if a transient filesystem/Isar error
  /// occurred and the job remains in `reconcilingLibrary` for retry.
  Future<bool> _reconcileLibraryForJob(DownloadJob job) async {
    final destPath = job.destinationPath;
    final partialPath = job.partialPath;
    final destExists =
        destPath != null &&
        destPath.isNotEmpty &&
        await File(destPath).exists();
    final partialExists =
        partialPath != null &&
        partialPath.isNotEmpty &&
        await File(partialPath).exists();

    if (!destExists && !partialExists) {
      await _jobStore.transitionState(
        job.jobId,
        expectedEpoch: job.epoch,
        toStatus: DownloadJobStatus.failed,
        failureReason:
            'Both partial and final FLAC files are missing during reconciliation',
      );
      return true;
    }

    if (destPath == null || destPath.isEmpty) {
      await _jobStore.transitionState(
        job.jobId,
        expectedEpoch: job.epoch,
        toStatus: DownloadJobStatus.failed,
        failureReason: 'Missing destinationPath during library reconciliation',
      );
      return true;
    }

    final fileToVerify = destExists ? destPath : partialPath!;

    final FlacVerificationResult verification;
    try {
      verification = await flacVerifier.verifyFile(fileToVerify);
    } on FileSystemException catch (e, s) {
      LoggerHelper.write(
        '$_tag: file access error reconciling ${job.jobId}',
        e,
        s,
      );
      await _safeRecordReconcileError(
        job,
        'File access error during reconciliation: $e',
      );
      return false;
    } on FlacIntegrityException catch (e) {
      await _jobStore.transitionState(
        job.jobId,
        expectedEpoch: job.epoch,
        toStatus: DownloadJobStatus.failed,
        failureReason: 'Corrupt or invalid FLAC during reconciliation: $e',
      );
      return true;
    } catch (e, s) {
      LoggerHelper.write(
        '$_tag: unexpected verification error reconciling ${job.jobId}',
        e,
        s,
      );
      await _safeRecordReconcileError(
        job,
        'Unexpected verification error during reconciliation: $e',
      );
      return false;
    }

    if (!verification.verificationStatus.isVerified) {
      await _jobStore.transitionState(
        job.jobId,
        expectedEpoch: job.epoch,
        toStatus: DownloadJobStatus.failed,
        failureReason:
            'Corrupt or invalid FLAC during reconciliation (${verification.verificationStatus.storageValue})',
      );
      return true;
    }

    if (!destExists && partialExists) {
      try {
        final destFile = File(destPath);
        if (await destFile.exists()) {
          await _safeRecordReconcileError(
            job,
            'Destination file appeared unexpectedly before rename: $destPath',
          );
          return false;
        }
        await File(partialPath).rename(destPath);
      } on FileSystemException catch (e, s) {
        LoggerHelper.write(
          '$_tag: rename failed during reconciliation for ${job.jobId}',
          e,
          s,
        );
        await _safeRecordReconcileError(
          job,
          'Rename error during reconciliation: $e',
        );
        return false;
      }
    }

    final song = Song()
      ..path = destPath
      ..title = job.title
      ..artist = job.artist
      ..album = job.album
      ..year = job.year
      ..duration = verification.duration?.inMilliseconds ?? job.durationMs
      ..isrc = job.isrc
      ..sourceProvider = job.providerId
      ..sourceServerId = job.serverId
      ..originalFormat = 'flac'
      ..provenanceStatus = 'unverified'
      ..verificationStatus = verification.verificationStatus.storageValue
      ..bitDepth = verification.bitDepth
      ..sampleRate = verification.sampleRate
      ..needsEnrichment = true
      ..dateAdded = DateTime.now();

    try {
      final canonicalDestKey = DownloadJobStore.buildCanonicalDestKey(destPath);
      final bool completed;
      if (upsertSongOverride != null) {
        await _performSongUpsert(_isar, song);
        completed = await _jobStore.transitionState(
          job.jobId,
          expectedEpoch: job.epoch,
          toStatus: DownloadJobStatus.completed,
          clearOwnership: true,
        );
      } else {
        final existingRes = await _jobStore.getDestinationReservation(
          canonicalDestKey,
        );
        completed = await _jobStore.completeLibraryReconciliation(
          job.jobId,
          expectedEpoch: job.epoch,
          song: song,
          expectedWorkerId: job.activeWorkerId,
          expectedClaimEpoch: job.claimEpoch,
          canonicalDestKey: existingRes != null ? canonicalDestKey : null,
          allowReservationFreeCompletion:
              existingRes == null && DownloadJobStore.isDesktopPlatform,
          syncCatalogInTxn: ArtistCatalog.syncInTxn,
        );
      }
      try {
        await DownloadFolders.remember(p.dirname(destPath));
      } catch (_) {}
      return completed;
    } catch (e, s) {
      LoggerHelper.write(
        '$_tag: library reconciliation deferred for ${job.jobId}',
        e,
        s,
      );
      await _safeRecordReconcileError(
        job,
        'Temporary Isar failure during reconciliation: $e',
      );
      // Keep job in reconcilingLibrary so the verified FLAC is preserved and
      // reconciliation can be retried idempotently.
      return false;
    }
  }

  Future<void> _safeRecordReconcileError(DownloadJob job, String reason) async {
    try {
      await _jobStore.transitionState(
        job.jobId,
        expectedEpoch: job.epoch,
        toStatus: DownloadJobStatus.reconcilingLibrary,
        failureReason: reason,
      );
    } catch (_) {}
  }

  static Future<void> _performSongUpsert(Isar isar, Song song) {
    final override = upsertSongOverride;
    if (override != null) {
      return override(isar, song);
    }
    return _upsertSongInIsar(isar, song);
  }

  static Future<void> _upsertSongInIsar(Isar isar, Song song) async {
    await isar.writeTxn(() async {
      final existing = await isar.songs
          .where()
          .pathEqualTo(song.path)
          .findFirst();
      if (existing != null) {
        song.id = existing.id;
      }
      await isar.songs.put(song);
      await ArtistCatalog.syncInTxn();
    });
  }

  Future<void> enqueueAll(List<OnlineSong> songs) async {
    for (final song in songs) {
      await enqueue(song);
    }
  }

  void cancel(String id) {
    _retryTimers.remove(id)?.cancel();
    _queue.remove(id);
    _active.remove(id);
    _losslessEpochs.remove(id);
    if (_losslessJobFlag.remove(id)) {
      unawaited(
        _jobStore.cancelJob(id).then((_) async {
          if (Platform.isAndroid && jobStoreOverride == null) {
            await const MethodChannelFlacRuntimeClient().cancelFlacWork(id);
          }
        }),
      );
    }
    state = Map.from(state)..remove(id);
    _pumpQueue();
  }

  /// Online music switched off: stop everything that has not finished.
  void cancelAll() {
    for (final id in [
      for (final e in state.entries)
        if (e.value.status == DownloadStatus.queued ||
            e.value.status == DownloadStatus.downloading ||
            e.value.status == DownloadStatus.retrying)
          e.key,
    ]) {
      cancel(id);
    }
  }

  void clearFailed() {
    state = {
      for (final e in state.entries)
        if (e.value.status != DownloadStatus.failed) e.key: e.value,
    };
  }

  Future<void> retryFailed(String id) async {
    final item = state[id];
    if (item == null || item.status != DownloadStatus.failed) return;
    if (!id.startsWith('opensubsonic:') && !id.startsWith('internet_archive:')) {
      state = Map.from(state)..remove(id);
      await enqueue(item.song);
      return;
    }

    final job = await _jobStore.getByJobId(id);
    if (job == null) return;
    final ok = await _jobStore.transitionState(
      id,
      expectedEpoch: job.epoch,
      toStatus: DownloadJobStatus.queued,
      clearOwnership: true,
      clearNextRetryAt: true,
      retryCount: 0,
    );
    if (!ok) return;

    _losslessEpochs[id] = job.epoch + 1;
    _losslessJobFlag.add(id);
    state = {
      ...state,
      id: item.copyWith(
        status: DownloadStatus.queued,
        progress: 0.0,
        retryCount: 0,
        clearNextRetryAt: true,
      ),
    };
    if (Platform.isAndroid && jobStoreOverride == null) {
      await const MethodChannelFlacRuntimeClient().enqueueFlacWork(id);
      _ensureAndroidLosslessSyncTimer();
    } else {
      if (!_queue.contains(id)) _queue.add(id);
      _pumpQueue();
    }
  }

  void _ensureAndroidLosslessSyncTimer() {
    if (!Platform.isAndroid || jobStoreOverride != null) return;
    if (_androidSyncTimer?.isActive == true) return;
    _androidSyncTimer = Timer.periodic(
      const Duration(milliseconds: 750),
      (_) => unawaited(_syncAndroidLosslessStates()),
    );
  }

  Future<void> _syncAndroidLosslessStates() async {
    if (_losslessJobFlag.isEmpty) {
      _androidSyncTimer?.cancel();
      _androidSyncTimer = null;
      return;
    }

    var anyPending = false;
    var anyCompleted = false;
    final ids = _losslessJobFlag.toList(growable: false);
    for (final id in ids) {
      final job = await _jobStore.getByJobId(id);
      final current = state[id];
      if (job == null || current == null) {
        _losslessJobFlag.remove(id);
        continue;
      }

      final mappedStatus = switch (job.status) {
        DownloadJobStatus.queued => DownloadStatus.queued,
        DownloadJobStatus.retrying => DownloadStatus.retrying,
        DownloadJobStatus.downloading ||
        DownloadJobStatus.verifying ||
        DownloadJobStatus.reconcilingLibrary => DownloadStatus.downloading,
        DownloadJobStatus.completed => DownloadStatus.completed,
        DownloadJobStatus.failed ||
        DownloadJobStatus.cancelled => DownloadStatus.failed,
        _ => DownloadStatus.queued,
      };

      final double mappedProgress;
      if (job.status == DownloadJobStatus.completed) {
        mappedProgress = 1.0;
        anyCompleted = true;
      } else if (job.status == DownloadJobStatus.reconcilingLibrary) {
        mappedProgress = 0.96;
      } else if (job.status == DownloadJobStatus.verifying) {
        mappedProgress = 0.88;
      } else if (job.status == DownloadJobStatus.downloading &&
          job.expectedBytes != null &&
          job.expectedBytes! > 0) {
        mappedProgress =
            (0.15 + (job.downloadedBytes / job.expectedBytes!) * 0.70)
                .clamp(0.15, 0.85);
      } else {
        mappedProgress = current.progress;
      }

      if (job.status == DownloadJobStatus.cancelled) {
        _losslessJobFlag.remove(id);
        state = Map.from(state)..remove(id);
        continue;
      }

      state = {
        ...state,
        id: current.copyWith(
          status: mappedStatus,
          progress: mappedProgress,
          retryCount: job.retryCount,
          nextRetryAt: job.nextRetryAt,
          clearNextRetryAt: job.nextRetryAt == null,
          error: job.failureReason,
        ),
      };

      if (DownloadJobStatus.activeOrPending.contains(job.status)) {
        anyPending = true;
      } else {
        _losslessJobFlag.remove(id);
      }
    }

    if (anyCompleted) {
      unawaited(enrichLibrary());
    }
    if (!anyPending) {
      _androidSyncTimer?.cancel();
      _androidSyncTimer = null;
    }
  }

  void _pumpQueue() {
    while (_active.length < _maxConcurrent && _queue.isNotEmpty) {
      final id = _queue.removeAt(0);
      if (Platform.isAndroid &&
          jobStoreOverride == null &&
          _losslessJobFlag.contains(id)) {
        continue;
      }
      final item = state[id];
      if (item != null && item.status == DownloadStatus.queued) {
        _active.add(id);
        state = {
          ...state,
          id: item.copyWith(status: DownloadStatus.downloading, progress: 0.1),
        };
        final isLossless = _losslessJobFlag.contains(id);
        unawaited(
          _executeDownload(
            item.song,
            queueId: id,
            preferredFormat: isLossless ? AudioFormat.flac : AudioFormat.aac,
            allowLossyFallback: !isLossless,
          ),
        );
      }
    }
  }

  /// Reads tags and covers of new library rows (the scanner's pass 2).
  @visibleForTesting
  static Future<void> Function() enrichLibrary = () =>
      LibraryScanner().enrichPendingSongs();

  /// Updates [id]'s entry only while it is still wanted (not cancelled).
  void _set(String id, DownloadItem Function(DownloadItem) change) {
    final item = state[id];
    if (item == null || !_active.contains(id)) return;
    state = {...state, id: change(item)};
  }

  Future<void> _executeDownload(
    OnlineSong song, {
    String? queueId,
    AudioFormat preferredFormat = AudioFormat.aac,
    bool allowLossyFallback = true,
  }) async {
    final id = queueId ?? song.videoId;
    final isPersistedLossless = _losslessJobFlag.contains(id);
    int? currentEpoch = _losslessEpochs[id];
    Directory? downloadDir;
    File? partialFile;
    var inReconcilingLibrary = false;
    var preservePartialOnError = false;
    var scheduledRetry = false;
    var persistedRetryCount = 0;
    Future<void> txChain = Future.value();
    bool cancelled() => !_active.contains(id);
    final cancelToken = CancellationToken(cancelled);

    Future<bool> transitionLossless(
      String toStatus, {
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
      if (!isPersistedLossless || currentEpoch == null) {
        return Future.value(true);
      }
      final completer = Completer<bool>();
      txChain = txChain
          .then((_) async {
            if (currentEpoch == null) {
              completer.complete(true);
              return;
            }
            final ok = await _jobStore.transitionState(
              id,
              expectedEpoch: currentEpoch!,
              toStatus: toStatus,
              serverId: serverId,
              sourceTrackId: sourceTrackId,
              partialPath: partialPath,
              destinationPath: destinationPath,
              downloadedBytes: downloadedBytes,
              expectedBytes: expectedBytes,
              etag: etag,
              lastModified: lastModified,
              retryCount: retryCount,
              nextRetryAt: nextRetryAt,
              clearNextRetryAt: clearNextRetryAt,
              lastFailureClass: lastFailureClass,
              failureReason: failureReason,
            );
            if (ok) {
              currentEpoch = currentEpoch! + 1;
              _losslessEpochs[id] = currentEpoch!;
            }
            completer.complete(ok);
          })
          .catchError((Object e, StackTrace s) {
            if (!completer.isCompleted) completer.completeError(e, s);
          });
      return completer.future;
    }

    try {
      final dir = downloadDirectoryOverride != null
          ? downloadDirectoryOverride!()
          : await getDownloadDirectory();
      downloadDir = dir;

      final initialJob = isPersistedLossless
          ? await _jobStore.getByJobId(id)
          : null;
      final isStartingRetry = initialJob?.status == DownloadJobStatus.retrying;
      persistedRetryCount = isStartingRetry
          ? (initialJob?.retryCount ?? 0) + 1
          : (initialJob?.retryCount ?? 0);

      if (isPersistedLossless) {
        final started = await transitionLossless(
          DownloadJobStatus.downloading,
          retryCount: isStartingRetry ? persistedRetryCount : null,
          clearNextRetryAt: true,
        );
        if (!started) return;
      }

      final prePersistedJob = isPersistedLossless
          ? await _jobStore.getByJobId(id)
          : null;

      final query = RecordingQuery(
        requestId: prePersistedJob?.sourceTrackId ?? id,
        title: song.title,
        artist: song.artist,
        album: song.album,
        durationMs: song.durationMs,
        year: song.year,
        videoId: song.videoId,
        thumbnail: song.thumbnail,
        preferredFormat: preferredFormat,
        allowLossyFallback: allowLossyFallback,
      );

      final List<AudioSourceProvider> candidates;
      if (preferredFormat == AudioFormat.flac) {
        final pinned = prePersistedJob != null
            ? providerRegistry.byId(prePersistedJob.providerId)
            : null;
        if (pinned != null &&
            pinned.supportedFormats.contains(AudioFormat.flac)) {
          candidates = [pinned];
        } else {
          candidates = providerRegistry.providers
              .where((p) => p.supportedFormats.contains(AudioFormat.flac))
              .toList();
        }
      } else {
        candidates = providerRegistry.providers
            .where((p) => p.id != 'opensubsonic' && p.id != 'internet_archive')
            .toList();
      }

      AudioSourceProvider? chosenProvider;
      SourceMatch? match;
      for (final provider in candidates) {
        final candidate = await provider.resolveMatch(query, cancelToken);
        if (candidate != null) {
          chosenProvider = provider;
          match = candidate;
          break;
        }
      }
      if (chosenProvider == null || match == null) {
        throw Exception('no audio source provider could resolve this track');
      }
      if (cancelled()) return;

      final persistedJob = isPersistedLossless
          ? await _jobStore.getByJobId(id)
          : null;

      final baseName = getTargetFileName(
        song.artist ?? '',
        song.title,
        extension: match.format.extension,
      );

      final File finalFile;
      if (persistedJob != null &&
          persistedJob.partialPath != null &&
          persistedJob.destinationPath != null &&
          DownloadJobStore.isSafePartialPath(persistedJob.partialPath!, dir) &&
          !await File(persistedJob.destinationPath!).exists()) {
        finalFile = File(persistedJob.destinationPath!);
        partialFile = File(persistedJob.partialPath!);
      } else {
        finalFile = resolveUniqueFile(dir, baseName);
        partialFile = File('${finalFile.path}.partial');
      }

      final resumeFromByte = (isPersistedLossless && await partialFile.exists())
          ? await partialFile.length()
          : 0;

      if (isPersistedLossless) {
        final updatedPaths = await transitionLossless(
          DownloadJobStatus.downloading,
          serverId: match.sourceServerId,
          sourceTrackId: match.sourceTrackId,
          partialPath: partialFile.path,
          destinationPath: finalFile.path,
          downloadedBytes: resumeFromByte,
        );
        if (!updatedPaths) return;
      }

      _set(id, (i) => i.copyWith(progress: 0.15));

      final SourceDownloadResult result;
      if (chosenProvider is OpenSubsonicProvider) {
        result = await chosenProvider.downloadResumable(
          match,
          partialFile,
          resumeFromByte: resumeFromByte,
          expectedEtag: persistedJob?.etag,
          expectedLastModified: persistedJob?.lastModified,
          expectedTotalBytes: persistedJob?.expectedBytes,
          onTransferMetadata:
              ({
                int? downloadedBytes,
                int? expectedBytes,
                String? etag,
                String? lastModified,
              }) {
                if (isPersistedLossless && !cancelled()) {
                  unawaited(
                    transitionLossless(
                      DownloadJobStatus.downloading,
                      downloadedBytes: downloadedBytes,
                      expectedBytes: expectedBytes,
                      etag: etag,
                      lastModified: lastModified,
                    ),
                  );
                }
              },
          onProgress: (p) => _set(
            id,
            (i) => i.copyWith(progress: (0.15 + p).clamp(0.15, 0.95)),
          ),
          cancel: cancelToken,
        );
      } else if (chosenProvider is InternetArchiveProvider) {
        result = await chosenProvider.downloadResumable(
          match,
          partialFile,
          resumeFromByte: resumeFromByte,
          expectedEtag: persistedJob?.etag,
          expectedLastModified: persistedJob?.lastModified,
          expectedTotalBytes: persistedJob?.expectedBytes,
          onTransferMetadata:
              ({
                int? downloadedBytes,
                int? expectedBytes,
                String? etag,
                String? lastModified,
              }) {
                if (isPersistedLossless && !cancelled()) {
                  unawaited(
                    transitionLossless(
                      DownloadJobStatus.downloading,
                      downloadedBytes: downloadedBytes,
                      expectedBytes: expectedBytes,
                      etag: etag,
                      lastModified: lastModified,
                    ),
                  );
                }
              },
          onProgress: (p) => _set(
            id,
            (i) => i.copyWith(progress: (0.15 + p).clamp(0.15, 0.95)),
          ),
          cancel: cancelToken,
        );
      } else {
        result = await chosenProvider.download(
          match,
          partialFile,
          resumeFromByte: resumeFromByte,
          onProgress: (p) => _set(
            id,
            (i) => i.copyWith(progress: (0.15 + p).clamp(0.15, 0.95)),
          ),
          cancel: cancelToken,
        );
      }

      var verifiedStatus = result.verificationStatus;
      var verifiedSampleRate = result.sampleRate;
      var verifiedBitDepth = result.bitDepth;
      var verifiedDurationMs = result.durationMs;

      if (result.format == AudioFormat.flac) {
        if (isPersistedLossless) {
          final verifyingOk = await transitionLossless(
            DownloadJobStatus.verifying,
            downloadedBytes: await partialFile.exists()
                ? await partialFile.length()
                : 0,
            expectedBytes: result.expectedBytes,
            etag: result.etag,
            lastModified: result.lastModified,
          );
          if (!verifyingOk) return;
        }

        final verification = await flacVerifier.verifyFile(
          partialFile.path,
          cancel: cancelToken,
          onProgress: (vp) => _set(
            id,
            (i) => i.copyWith(progress: (0.85 + vp * 0.10).clamp(0.85, 0.95)),
          ),
        );
        if (verification.verificationStatus ==
            FlacVerificationStatus.cancelled) {
          return;
        }
        if (!verification.verificationStatus.isVerified) {
          throw FlacIntegrityException(verification);
        }
        verifiedStatus = verification.verificationStatus.storageValue;
        verifiedSampleRate = verification.sampleRate ?? verifiedSampleRate;
        verifiedBitDepth = verification.bitDepth ?? verifiedBitDepth;
        verifiedDurationMs =
            verification.duration?.inMilliseconds ?? verifiedDurationMs;
      }

      if (cancelled()) return;
      if (isPersistedLossless) {
        // Persist write-ahead reconciliation intent (both partialPath and
        // destinationPath) BEFORE renaming so crashes before or after rename
        // remain recoverable without re-downloading.
        final reconciledStateOk = await transitionLossless(
          DownloadJobStatus.reconcilingLibrary,
          partialPath: partialFile.path,
          destinationPath: finalFile.path,
        );
        if (!reconciledStateOk) return;
      }
      inReconcilingLibrary = true;
      if (await finalFile.exists()) {
        throw StateError(
          'Destination file already exists before rename: ${finalFile.path}',
        );
      }
      await partialFile.rename(finalFile.path);
      partialFile = null;

      // Tagged after the rename: the tagger detects the format by extension.
      try {
        await MetadataGod.writeMetadata(
          file: finalFile.path,
          metadata: Metadata(
            title: result.title,
            artist: result.artist,
            albumArtist: result.artist,
            album: result.album,
            year: result.year,
            picture: result.coverBytes == null || result.coverMimeType == null
                ? null
                : Picture(
                    data: Uint8List.fromList(result.coverBytes!),
                    mimeType: result.coverMimeType!,
                  ),
          ),
        );
      } catch (e) {
        LoggerHelper.write('$_tag: tag write failed', e);
      }

      // Into the library at once; the scanner's second pass then reads the
      // tags like any local file (album and artist entries, cover).
      final newSong = Song()
        ..path = finalFile.path
        ..title = result.title
        ..artist = result.artist
        ..album = result.album
        ..year = result.year
        ..artPath = result.artPath
        ..lyrics = result.lyrics
        ..duration = verifiedDurationMs
        ..isrc = result.isrc
        ..sourceProvider = result.sourceProvider
        ..sourceServerId = result.sourceServerId
        ..originalFormat = result.originalFormat
        ..provenanceStatus = result.provenanceStatus
        ..verificationStatus = verifiedStatus
        ..bitDepth = verifiedBitDepth
        ..sampleRate = verifiedSampleRate
        ..needsEnrichment = true
        ..dateAdded = DateTime.now();

      await _performSongUpsert(_isar, newSong);
      await DownloadFolders.remember(dir.path);
      unawaited(
        enrichLibrary().catchError(
          (Object e) => LoggerHelper.write('$_tag: library read failed', e),
        ),
      );

      if (Platform.isAndroid) {
        try {
          await const MethodChannel(
            'com.looper.music/broadcast',
          ).invokeMethod('rescanMedia', {'path': finalFile.path});
        } catch (_) {}
      }

      if (isPersistedLossless) {
        await transitionLossless(DownloadJobStatus.completed);
      }

      _set(
        id,
        (i) => i.copyWith(status: DownloadStatus.completed, progress: 1.0),
      );
    } on DownloadCancelledException {
      if (isPersistedLossless) {
        await _jobStore.cancelJob(id);
      }
      return;
    } catch (e) {
      LoggerHelper.write('$_tag: download failed for ${song.title}', e);
      final classification = FailureClassifier.classify(e);
      if (isPersistedLossless &&
          !inReconcilingLibrary &&
          classification.isTransient &&
          !cancelled()) {
        final nextRetry = retryPolicy.computeNextRetryAt(
          currentRetryCount: persistedRetryCount,
          retryAfter: classification.retryAfter,
        );
        if (nextRetry != null) {
          preservePartialOnError = true;
          final actualBytes =
              (partialFile != null && await partialFile.exists())
              ? await partialFile.length()
              : 0;
          final scheduled = await transitionLossless(
            DownloadJobStatus.retrying,
            downloadedBytes: actualBytes,
            nextRetryAt: nextRetry,
            lastFailureClass: classification.reasonCode,
            failureReason: classification.message,
          );
          if (scheduled && currentEpoch != null && !cancelled()) {
            scheduledRetry = true;
            _set(
              id,
              (i) => i.copyWith(
                status: DownloadStatus.retrying,
                retryCount: persistedRetryCount,
                nextRetryAt: nextRetry,
                error: classification.message,
              ),
            );
            _scheduleRetryTimer(
              id,
              currentEpoch!,
              nextRetry.difference(retryPolicy.clock()),
            );
            return;
          }
        }
      }

      if (isPersistedLossless) {
        if (inReconcilingLibrary) {
          // Verified final FLAC is already on disk; preserve reconcilingLibrary
          // state instead of marking failed or deleting the file.
          await transitionLossless(
            DownloadJobStatus.reconcilingLibrary,
            lastFailureClass: classification.reasonCode,
            failureReason: e.toString(),
          );
        } else {
          final actualBytes =
              (partialFile != null && await partialFile.exists())
              ? await partialFile.length()
              : 0;
          await transitionLossless(
            DownloadJobStatus.failed,
            downloadedBytes: actualBytes,
            clearNextRetryAt: true,
            lastFailureClass: classification.reasonCode,
            failureReason: e.toString(),
          );
        }
      }
      _set(
        id,
        (i) => i.copyWith(
          status: DownloadStatus.failed,
          clearNextRetryAt: true,
          error: e.toString(),
        ),
      );
    } finally {
      // Cancelled or permanent failure before verification/intent: never leave
      // a half-written `.partial` behind. Preserve `.partial` when already in
      // `reconcilingLibrary` or when a retry is scheduled.
      final leftover = partialFile;
      final dir = downloadDir;
      if (!inReconcilingLibrary &&
          !preservePartialOnError &&
          leftover != null &&
          dir != null &&
          DownloadJobStore.isSafePartialPath(leftover.path, dir)) {
        try {
          if (await leftover.exists()) await leftover.delete();
        } catch (_) {}
      }
      if (!scheduledRetry) {
        _losslessEpochs.remove(id);
        _losslessJobFlag.remove(id);
      }
      _active.remove(id);
      _pumpQueue();
    }
  }

  /// Where downloads go when the folder works: the chosen folder, else
  /// Music/Looper. Creates nothing.
  static String preferredDownloadPath() {
    final chosen = OnlineSettingsNotifier.current.downloadDir?.trim();
    if (chosen != null && chosen.isNotEmpty) return chosen;
    if (Platform.isAndroid) return '/storage/emulated/0/Music/Looper';
    final home =
        Platform.environment['HOME'] ??
        Platform.environment['USERPROFILE'] ??
        '';
    return p.join(home, 'Music', 'Looper');
  }

  static Future<Directory> getDownloadDirectory() async {
    var downloadDir = OnlineSettingsNotifier.current.downloadDir;
    if (downloadDir == null || downloadDir.trim().isEmpty) {
      try {
        final raw = await LocalJsonStore.read('online_settings');
        if (raw is Map && raw['downloadDir'] is String) {
          downloadDir = raw['downloadDir'] as String;
        }
      } catch (_) {}
    }

    if (downloadDir != null && downloadDir.trim().isNotEmpty) {
      final dir = Directory(downloadDir.trim());
      try {
        if (!dir.existsSync()) dir.createSync(recursive: true);
        return dir;
      } catch (e) {
        LoggerHelper.write(
          '$_tag: custom downloadDir $downloadDir failed to create/open: $e',
        );
      }
    }

    if (Platform.isAndroid) {
      final dir = Directory('/storage/emulated/0/Music/Looper');
      try {
        if (!dir.existsSync()) dir.createSync(recursive: true);
        return dir;
      } catch (_) {
        final extDirs = await getExternalStorageDirectories(
          type: StorageDirectory.music,
        );
        final fallback =
            extDirs?.firstOrNull ?? (await getApplicationDocumentsDirectory());
        return fallback;
      }
    } else {
      final home =
          Platform.environment['HOME'] ??
          Platform.environment['USERPROFILE'] ??
          '';
      final dir = Directory(p.join(home, 'Music', 'Looper'));
      if (!dir.existsSync()) dir.createSync(recursive: true);
      return dir;
    }
  }
}

/// What a download is tagged with: the listing, filled in from the song's
/// details and the saved online row. A field nobody states stays null.
OnlineSong mergeDownloadInfo(
  OnlineSong listed,
  OnlineSong? details,
  Song? row,
) => OnlineSong(
  videoId: listed.videoId,
  title: listed.title,
  artist: listed.artist ?? details?.artist ?? row?.artist,
  album: listed.album ?? details?.album ?? row?.album,
  durationMs: listed.durationMs ?? details?.durationMs ?? row?.duration,
  // Details carry the largest picture; a listing's can be a small one.
  thumbnail: details?.thumbnail ?? listed.thumbnail ?? row?.artPath,
  videoType: listed.videoType ?? details?.videoType,
  year: listed.year ?? details?.year ?? row?.year,
);

/// Cover URLs to try, best first: googleusercontent art asked at 1200 px;
/// for a video, its largest frame, then whatever the listing had.
List<String> coverCandidates(String videoId, String? thumbnail) {
  final t = thumbnail;
  if (t != null && t.contains('googleusercontent.com')) {
    final big = t.replaceFirst(
      RegExp(r'=w\d+-h\d+[^/?#]*'),
      '=w1200-h1200-l90-rj',
    );
    return {big, t}.toList();
  }
  return {
    'https://i.ytimg.com/vi/$videoId/maxresdefault.jpg',
    'https://i.ytimg.com/vi/$videoId/hq720.jpg',
    if (t != null && t.startsWith('http')) t,
  }.toList();
}

class Cover {
  const Cover(this.bytes, this.mimeType);
  final Uint8List bytes;
  final String mimeType;
}

/// The song's cover, square (a 16:9 video frame is cropped to its
/// centre), or null when none could be fetched.
Future<Cover?> downloadCover(String videoId, String? thumbnail) async {
  for (final url in coverCandidates(videoId, thumbnail)) {
    try {
      final res = await InnerTube.instance.client
          .get(Uri.parse(url))
          .timeout(const Duration(seconds: 10));
      if (res.statusCode != 200 || res.bodyBytes.length < 1024) continue;
      return await squareCover(res.bodyBytes);
    } catch (_) {}
  }
  return null;
}

/// [bytes] as a square picture: unchanged when already square, else the
/// centre square as PNG.
Future<Cover> squareCover(Uint8List bytes) async {
  final codec = await ui.instantiateImageCodec(bytes);
  final image = (await codec.getNextFrame()).image;
  try {
    final w = image.width, h = image.height;
    if ((w - h).abs() <= 2) return Cover(bytes, _mimeOf(bytes));
    final side = math.min(w, h);
    final recorder = ui.PictureRecorder();
    ui.Canvas(recorder).drawImageRect(
      image,
      ui.Rect.fromLTWH(
        (w - side) / 2,
        (h - side) / 2,
        side.toDouble(),
        side.toDouble(),
      ),
      ui.Rect.fromLTWH(0, 0, side.toDouble(), side.toDouble()),
      ui.Paint()..filterQuality = ui.FilterQuality.high,
    );
    final square = await recorder.endRecording().toImage(side, side);
    final png = await square.toByteData(format: ui.ImageByteFormat.png);
    square.dispose();
    return Cover(png!.buffer.asUint8List(), 'image/png');
  } finally {
    image.dispose();
  }
}

String _mimeOf(Uint8List b) =>
    b.length > 3 && b[0] == 0x89 && b[1] == 0x50 ? 'image/png' : 'image/jpeg';

/// Folders downloads went to. The Downloads list, the library clean-up
/// and taste scoring all ask here; on Android without All Files Access a
/// download can land in the app's own music folder instead of Music/Looper.
abstract final class DownloadFolders {
  static const _key = 'online_download_dirs';
  static final Set<String> _dirs = {};
  static bool _loaded = false;

  static Future<Set<String>> all() async {
    if (!_loaded) {
      _loaded = true;
      final raw = await LocalJsonStore.read(_key);
      if (raw is List) _dirs.addAll(raw.whereType<String>());
    }
    return {..._dirs, DownloadsNotifier.preferredDownloadPath()};
  }

  static Future<void> remember(String dir) async {
    await all();
    if (_dirs.add(dir)) await LocalJsonStore.write(_key, _dirs.toList());
  }

  /// Whether [path] is a file inside one of [dirs].
  static bool contains(String path, Iterable<String> dirs) =>
      !path.startsWith('yt:') &&
      dirs.any((d) => d.isNotEmpty && p.isWithin(d, path));

  @visibleForTesting
  static void resetForTesting() {
    _dirs.clear();
    _loaded = false;
  }
}
