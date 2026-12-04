# PHASE 5D.1.1 — WORKMANAGER ARCHITECTURE CORRECTION

**Repository:** `C:\Users\advai\.gemini\antigravity\scratch\Music-Research\Looper`  
**Milestone:** 5D.1.1 (Design Correction Only — No Source, Gradle, or Manifest Edits)  
**Supersedes / Corrects:** Ambiguities in [PHASE_5D_1_ANDROID_BACKGROUND_EXECUTION_DESIGN.md](file:///C:/Users/advai/.gemini/antigravity/scratch/Music-Research/Looper/PHASE_5D_1_ANDROID_BACKGROUND_EXECUTION_DESIGN.md)

---

## 1. Unique-Work Scheduling Policy (`ExistingWorkPolicy.APPEND_OR_REPLACE`)

### Why `KEEP` and `REPLACE` Both Fail for In-Worker Retry Scheduling
When `FlacDownloadWorker` (WorkManager) is actively running under unique name `"flac:$jobId"`, encounters a transient failure, persists `nextRetryAt` in Isar, and schedules the next retry **before** returning from `doWork()`:
- **`ExistingWorkPolicy.REPLACE`** cancels the currently running `FlacDownloadWorker` itself before `doWork()` returns, causing premature coroutine cancellation and cleanup races.
- **`ExistingWorkPolicy.KEEP`** sees `"flac:$jobId"` is still `RUNNING`, silently discards the new retry request, and once the current worker returns `Result.success()`, **no future retry is scheduled**.

### Recommended Policy: `ExistingWorkPolicy.APPEND_OR_REPLACE`
- **Scheduling a retry from inside a running worker:**
  - Enqueue `OneTimeWorkRequest` on unique name `"flac:$jobId"` (with tag `"flac:$jobId"`, `NetworkType.CONNECTED`, and `initialDelay = max(0, nextRetryAt - now)`) using **`ExistingWorkPolicy.APPEND_OR_REPLACE`**.
  - `APPEND_OR_REPLACE` does **not** cancel the currently running worker, does **not** drop the retry, and guarantees the successor worker cannot start until the current worker finishes `doWork()` and shuts down its resources.
  - Because the current worker **always returns `Result.success()`** (never `Result.retry()` or `Result.failure()`), WorkManager never blocks the appended successor and never runs its own `BackoffPolicy`.
- **Initial user enqueue (`enqueueLossless`):**
  - Enqueue `"flac:$jobId"` with `ExistingWorkPolicy.KEEP` (and `setExpedited(OutOfQuotaPolicy.RUN_AS_NON_EXPEDITED_WORK_REQUEST)` on API 31+) so duplicate taps while `ENQUEUED` or `RUNNING` do not queue redundant work.
- **Cancellation (`cancelJob`):**
  - `WorkManager.cancelUniqueWork("flac:$jobId")` atomically cancels both the active worker and any `APPEND_OR_REPLACE` successor, while `IsarDownloadJobStore.cancelJob(jobId)` increments `epoch` and sets `status = cancelled`.
- **No infinite chain:** A successor only schedules another retry if it runs, fails transiently, and `retryCount < RetryPolicy.maxRetries`.

---

## 2. Single Execution Ownership Model

- **WorkManager (`FlacDownloadWorker`) is the sole execution owner on Android** for both foreground and background lossless FLAC downloads.
- **No competing `DownloadsNotifier` HTTP transfer on Android:**
  - `DownloadsNotifier.enqueueLossless(...)` persists the `DownloadJob` in Isar (`status = queued`, `epoch = 1`) and immediately enqueues `WorkManager` unique work `"flac:$jobId"` (`delay = 0`, expedited on API 31+).
  - `DownloadsNotifier` does **not** run a separate foreground `_executeDownload()` on Android; instead, it observes Isar (`isar.downloadJobs.watchObject` / `watchLazy`) and an optional in-process progress port (`IsolateNameServer` when the UI isolate is alive) to render `queued`, `downloading`, `retrying`, `completed`, and `failed` states.
  - Backgrounding the app mid-download requires **no handoff** because WorkManager already owns the active transfer.
  - Desktop/unit tests without Android `WorkManager` continue to use the existing Dart executor path.

---

## 3. Corrected Worker Lifecycle

```text
[User taps Download FLAC]
   │
   ▼
Isar: enqueueIfAbsent(status=queued, epoch=1) ──► WorkManager.enqueueUniqueWork("flac:$jobId", KEEP, delay=0, CONNECTED)
   │
   ▼
[FlacDownloadWorker.doWork() starts]
   ├─► Atomic Isar claim: claimForExecution(jobId) inside writeTxn
   │     ├─► Already claimed / cancelled / completed / future nextRetryAt? ──► Return Result.success() (no-op)
   │     └─► Claimed (status -> downloading, epoch++)
   │
   ├─► [Success] -> FlacVerifier -> write-ahead reconciling_library -> rename -> Song upsert -> completed -> Return Result.success()
   │
   ├─► [Permanent failure / FlacIntegrityException] -> status=failed, nextRetryAt=null -> Return Result.success()
   │
   ├─► [Transient failure & retryCount < maxRetries]
   │     └─► Persist status=retrying, nextRetryAt=T -> enqueueUniqueWork("flac:$jobId", APPEND_OR_REPLACE, delay=T-now) -> Return Result.success()
   │
   └─► [OS stops worker at 10-min limit / onStopped()]
         └─► Abort HTTP stream & close sink; preserve .partial; leave status=queued (or schedule immediate APPEND_OR_REPLACE)
```

---

## 4. Ten-Minute WorkManager Execution Limit Handling

1. **Stream & handle shutdown:** When Android invokes `FlacDownloadWorker.onStopped()` (e.g., at the 10-minute limit), Kotlin signals the Dart worker to cancel its `CancellationToken` (calling `sub.cancel()` and `await sink.close()` in `OpenSubsonicClient.streamTrack`), with a short ~2s grace timeout before `flutterEngine.destroy()`.
2. **Partial-file preservation:** Because `onStopped()` is an OS preemption (not user cancellation), `.partial` is **not** deleted; the next run reconciles `downloadedBytes` against the actual `.partial` file length on disk and resumes via Stage 5B `Range: bytes=N-` + `If-Range`.
3. **Foreground worker decision:** Ordinary `WorkManager` + Stage 5B HTTP resume handles slow networks across 10-minute slices without `FOREGROUND_SERVICE_DATA_SYNC` 6h/24h Android 15+ caps or Play Console FGS declarations. `WorkManager.setForeground(...)` remains an optional future enhancement only if telemetry shows frequent 10-minute preemptions.

---

## 5. Headless Flutter Proof-of-Concept Plan (Pre-Stage 5D.2 Gate)

Before building the full worker, a minimal **5D.2a POC** must prove:
1. `FlacPocWorker : CoroutineWorker` switches to `Dispatchers.Main` to construct a headless `FlutterEngine(applicationContext)` and execute `@pragma('vm:entry-point') void flacBackgroundPocMain()`.
2. **Selective plugin registration** (avoiding `GeneratedPluginRegistrant.registerWith(engine)`): register only `PathProviderPlugin`, `FlutterSecureStoragePlugin`, `IsarCommunityFlutterLibsPlugin`, `MetadataGodPlugin`, and our background `MethodChannel` so Activity-dependent or media-playback plugins (`mpv_audio_kit`, `webview_flutter`, `file_picker`, `share_plus`, `gal`, `flutter_displaymode`) are never initialized in a headless worker.
3. Inside `flacBackgroundPocMain()`: call `DartPluginRegistrant.ensureInitialized()`, `DbService.init()`, `MetadataGod.initialize()`, read a `DownloadJob` from Isar, return the result over `MethodChannel`, and verify `flutterEngine.destroy()` completes cleanly on `Dispatchers.Main` with zero `Activity` context.

---

## 6. Cross-Process Locking (Atomic Execution Claim)

Stale `epoch` checks alone only protect writers after a read; to prevent two workers/isolates from reading the same `queued` state and both starting HTTP transfers:
- Add `IsarDownloadJobStore.claimForExecution(String jobId, {required DateTime now})` executing inside a **single `Isar.writeTxn`**:
  - Reads `job` by unique `jobId`.
  - Allows claim **only if**:
    - `job.status == DownloadJobStatus.queued`, **OR**
    - `(job.status == DownloadJobStatus.retrying && (job.nextRetryAt == null || !job.nextRetryAt!.isAfter(now)))`.
  - Rejects (`return null`) if `status` is `downloading`, `verifying`, `reconciling_library`, `completed`, `failed`, `cancelled`, or `retrying` with a future `nextRetryAt`.
  - Atomically updates `status = DownloadJobStatus.downloading`, `epoch = job.epoch + 1`, `nextRetryAt = null`, `updatedAt = now`, and increments `retryCount` if transitioning from `retrying`.
- Because Isar serializes `writeTxn` across isolates/threads in the process, at most **one** runner can ever obtain a non-null claimed `DownloadJob`; the losing runner exits immediately with `Result.success()`.

---

## 7. Retry Policy Ownership & WorkManager Interaction

- **Sole authority:** Dart's `RetryPolicy` and Isar's `nextRetryAt` remain the sole retry/backoff authority. WorkManager `BackoffPolicy` is never used.
- **Network constraint loss:** `Constraints(NetworkType.CONNECTED)` prevents WorkManager from starting offline; mid-transfer drops are classified by Dart's `FailureClassifier`, which persists `nextRetryAt` and schedules `APPEND_OR_REPLACE`.
- **Worker process interruption:** `recoverInterruptedJobs()` reconciles `.partial` bytes and resets `downloading`/`verifying` to `queued`; WorkManager re-runs or startup recovery picks it up.
- **Worker wakes when job is no longer due:** `claimForExecution` returns `null` and the worker exits immediately with `Result.success()`.

---

## 8. Updated Implementation Stages & Test Gates

1. **Stage 5D.2a — Headless Engine POC + `claimForExecution`:** Implement `claimForExecution` in `DownloadJobStore` (with Isar multi-isolate/concurrent claim tests) and run the minimal `FlacPocWorker` on an Android emulator/device verifying Isar + `MetadataGod` + clean `destroy()` with no `Activity`. **Gate:** POC passes on Android emulator/device before wiring downloads.
2. **Stage 5D.2b — WorkManager Single-Owner Integration:** Wire `FlacDownloadWorker` (`APPEND_OR_REPLACE` for retries, `KEEP` + expedited for initial enqueue), make `DownloadsNotifier` observe Isar on Android, and run desktop unit tests + Android instrumented `WorkManagerTestInitHelper` + physical/emulator kill/reboot/cancel/network tests.

---

## 9. Remaining Unresolved Risks

- **Selective plugin registration on AGP 9.3.1 / Kotlin 2.4.20 / `compileSdk 37`:** Must be empirically verified in Stage 5D.2a POC (specifically `IsarCommunityFlutterLibsPlugin` and `MetadataGodPlugin` / `flutter_rust_bridge 2.11.1` without `Activity`).
- **Isar multi-isolate instance sharing vs. separate processes:** All WorkManager workers and `MainActivity` run in the same Android app process (`com.looper.music`), so Isar's multi-isolate access (`Isar.getInstance()` / `Isar.open` on same directory) must be verified in the 5D.2a POC when `MainActivity` is simultaneously open.
- **Force-Stop OS behavior:** Android clears all WorkManager tasks on Force-Stop until the user manually relaunches the app.
