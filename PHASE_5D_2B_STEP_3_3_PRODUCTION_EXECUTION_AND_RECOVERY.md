# Stage 5D.2b — Step 3.3: Production Execution and Recovery Integration

## 1. Summary

Step 3.3 completes durable WorkManager scheduling, delayed retry handoff, Android process-death recovery, and UI job-status synchronization while keeping WorkManager as the sole Android execution owner and leaving the YouTube Music downloader untouched.

> [!WARNING]
> **Validation Boundary & Prerequisites**:
> This implementation is **NOT** claimed to be production-ready until Android build and end-to-end device/emulator testing succeed.
> - **Missing Android/JVM Prerequisites**: `gradlew.bat`, JDK (`java`), `kotlinc`, `gradle`, and an Android SDK / device or emulator.
> - **Host Policy Block**: `flutter_tester.exe` is blocked by Windows Application Control / Smart App Control (WDAC).

---

## 2. Brief Source Check Results

- **`clearOwnership: true` safety**: Verified in [flac_background_worker.dart](file:///C:/Users/advai/.gemini/antigravity/scratch/Music-Research/Looper/lib/features/online/data/flac_background_worker.dart) that `reserveDestination` and `renamePartialToFinalNoOverwrite` failures now pass `expectedWorkerId: workerId` and `expectedClaimEpoch: claimEpoch` alongside `clearOwnership: true` *after* `renamePartialToFinalNoOverwrite` and `releaseDestinationReservation` have awaited completion, while the native `JobLockManager` lease remains held until `FlacWorkerCoordinator.cleanupIdempotent` finishes.
- **User cancellation vs. WorkManager interruption**: Verified that `FlacDownloadWorker.onStopped()` passes `isUserCancelled = false` (`WORKMANAGER_INTERRUPTION`) and `_handleStop()` only deletes `.partial` and calls `finalizeCancellationCleanup` when Isar's status is `DownloadJobStatus.cancelled`.

---

## 3. Implementation Details

### 1. Durable WorkManager Scheduling & Retry Handoff
- [FlacDownloadWorker.kt](file:///C:/Users/advai/.gemini/antigravity/scratch/Music-Research/Looper/android/app/src/main/kotlin/com/looper/music/flac/FlacDownloadWorker.kt): Extended `enqueue(context, jobId, initialDelayMs, replaceExisting)` to support delayed `OneTimeWorkRequest` scheduling (`setInitialDelay`) and `ExistingWorkPolicy.REPLACE` / `KEEP`.
- [FlacRuntimeBridge.kt](file:///C:/Users/advai/.gemini/antigravity/scratch/Music-Research/Looper/android/app/src/main/kotlin/com/looper/music/flac/FlacRuntimeBridge.kt): Updated `enqueueFlacWork` to accept `initialDelayMs` and `replaceExisting`.
- [flac_background_worker.dart](file:///C:/Users/advai/.gemini/antigravity/scratch/Music-Research/Looper/lib/features/online/data/flac_background_worker.dart):
  - Forwarded `onTransferMetadata` in `downloadResumable` to persist `downloadedBytes`, `expectedBytes`, `etag`, and `lastModified` to Isar during transfer.
  - On transient errors, after `scheduleRetryHandoff` succeeds, `FlacBackgroundExecutor` enqueues the delayed WorkManager retry (`enqueueFlacWork(jobId, initialDelayMs: delayMs, replaceExisting: true)`) and calls `markWorkManagerEnqueued(jobId, expectedEpoch: currentEpoch + 1)`.

### 2. Android Process-Death Recovery, UI Status Sync & Sole Owner Guard
- [online_downloader.dart](file:///C:/Users/advai/.gemini/antigravity/scratch/Music-Research/Looper/lib/features/online/data/online_downloader.dart):
  - `recoverPersistedLosslessJobs()` passes Android's `getProcessInstanceId()` into `recoverInterruptedJobs` so stale ownership from an abrupt OS process death is detected and reclaimed via Step 2.1.4's Isar recovery protocol.
  - Staggered and future `retrying` jobs on Android are scheduled via `enqueueFlacWork(..., initialDelayMs: ...)` instead of UI-isolate `_scheduleRetryTimer`.
  - Added `_ensureAndroidLosslessSyncTimer()` / `_syncAndroidLosslessStates()` to sync Isar `DownloadJob` status, byte progress, retry count, `nextRetryAt`, and `failureReason` into `DownloadsNotifier.state` while Android FLAC jobs are active/pending, triggering `enrichLibrary()` on completion.
  - Added a defensive guard in `_pumpQueue()` so Android lossless jobs can never be executed in the UI isolate.

### 3. Tests Added ([flac_background_worker_test.dart](file:///C:/Users/advai/.gemini/antigravity/scratch/Music-Research/Looper/test/flac_background_worker_test.dart))
- `transient error triggers scheduleRetryHandoff with verified quiescence` (updated to assert `enqueueFlacWork`, `lastReplaceExisting == true`, and `markWorkManagerEnqueued`)
- `user cancellation deletes partial via native bridge and finalizes cleanup`
- `native rename failure releases reservation and clears ownership to failed`

---

## 4. Verification Results

| Check | Outcome | Details |
| :--- | :--- | :--- |
| `flutter analyze` | **Passed** | `No issues found! (ran in 9.9s)` |
| `flutter test test/flac_background_worker_test.dart` | **Blocked by host policy** | Compiled cleanly to `.dill`; `flutter_tester.exe` blocked by Windows Application Control (WDAC) |
| Android/Kotlin compilation & Gradle tests | **Unverified** | Missing `gradlew.bat`, JDK (`java`), `kotlinc`, `gradle`, and Android SDK |
| Android end-to-end execution | **Unverified** | Requires Android device or emulator build and runtime verification |

Stopping at the Step 3.3 validation boundary.
