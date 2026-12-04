# PHASE 5C IMPLEMENTATION REPORT — Retry & Backoff Scheduling

**Repository:** `C:\Users\advai\.gemini\antigravity\scratch\Music-Research\Looper`  
**Milestone:** 5C (Retry & Backoff Scheduling)  
**Scope:** Stage 5C only. No `WorkManager`, Android foreground service (Stage 5D), UI redesign, or YouTube Music AAC/Opus download lifecycle changes were made.

---

## 1. Architecture & State-Transition Changes

- **New `DownloadJobStatus.retrying` (`retrying`)** added to `DownloadJobStatus` and `DownloadJobStatus.activeOrPending` so jobs awaiting a scheduled retry deduplicate incoming `enqueueLossless` requests, protect their `.partial` file from `cleanupOrphanPartials`, and survive process restarts.
- **New `DownloadStatus.retrying` (`DownloadItem.retryCount`, `DownloadItem.nextRetryAt`)** exposed by `DownloadsNotifier` so transient failures surface as retrying (with attempt count and next retry timestamp) rather than permanent failures while retries remain.
- **Per-job `Timer` retry scheduler (`_retryTimers`)**:
  - When a transient failure occurs during `_executeDownload` and `retryPolicy.computeNextRetryAt(...)` returns a timestamp, `DownloadJob` transitions atomically to `DownloadJobStatus.retrying` (preserving `.partial` on disk), updates `DownloadItem` to `DownloadStatus.retrying`, and schedules a single `Timer` for the computed delay (no busy loops).
  - When the timer fires, `_scheduleRetryTimer` verifies `item.status == DownloadStatus.retrying`, `!_active.contains(id)`, and `_losslessEpochs[id] == expectedEpoch` before moving the job back to `queued` and calling `_pumpQueue()`.
  - `cancel(id)`, `cancelAll()`, and `ref.onDispose` cancel active retry timers; `cancelJob(id)` clears `nextRetryAt` and increments `epoch`, preventing stale timers or async callbacks from resurrecting a cancelled job.
  - Database transactions (`Isar.writeTxn`) are never held open during network transfers or retry delays.

---

## 2. Exact Changed / Added Files
- [lib/features/library/domain/models/models.dart](file:///C:/Users/advai/.gemini/antigravity/scratch/Music-Research/Looper/lib/features/library/domain/models/models.dart) — Added `DateTime? nextRetryAt` and `String? lastFailureClass` to `@collection class DownloadJob`.
- [lib/features/library/domain/models/models.g.dart](file:///C:/Users/advai/.gemini/antigravity/scratch/Music-Research/Looper/lib/features/library/domain/models/models.g.dart) — Regenerated `DownloadJobSchema` via `build_runner`; unrelated Riverpod `*.g.dart` files were restored unchanged.
- [lib/features/online/data/open_subsonic_client.dart](file:///C:/Users/advai/.gemini/antigravity/scratch/Music-Research/Looper/lib/features/online/data/open_subsonic_client.dart) — Added `Duration? retryAfter` to `OpenSubsonicHttpException` and `OpenSubsonicHttpException.parseRetryAfter(...)` (integer seconds and HTTP-date) for `408`, `429`, and `5xx` responses.
- [lib/features/online/data/retry_policy.dart](file:///C:/Users/advai/.gemini/antigravity/scratch/Music-Research/Looper/lib/features/online/data/retry_policy.dart) — Added `FailureClassification`, `FailureClassifier`, and `RetryPolicy` (bounded exponential backoff with injectable `clock`/`randomDouble` jitter and `Retry-After` cap).
- [lib/features/online/data/download_job_store.dart](file:///C:/Users/advai/.gemini/antigravity/scratch/Music-Research/Looper/lib/features/online/data/download_job_store.dart) — Added `DownloadJobStatus.retrying`, `retryCount`/`nextRetryAt`/`clearNextRetryAt`/`lastFailureClass` support in `transitionState`, `nextRetryAt = null` in `cancelJob`, `retrying` protection in `cleanupOrphanPartials`, and `retrying` `.partial` byte reconciliation in `recoverInterruptedJobs`.
- [lib/features/online/data/online_downloader.dart](file:///C:/Users/advai/.gemini/antigravity/scratch/Music-Research/Looper/lib/features/online/data/online_downloader.dart) — Integrated `FailureClassifier`, `RetryPolicy`, `Timer`-based retry scheduling, startup recovery of due/future retries with anti-storm staggering, `DownloadStatus.retrying` state exposure, and timer cleanup on cancel/dispose.
- [lib/features/library/presentation/screens/smart_views.dart](file:///C:/Users/advai/.gemini/antigravity/scratch/Music-Research/Looper/lib/features/library/presentation/screens/smart_views.dart) — Minimal status-label support for `DownloadStatus.retrying` (`Retrying (N)`).
- [test/isar_download_job_store_test.dart](file:///C:/Users/advai/.gemini/antigravity/scratch/Music-Research/Looper/test/isar_download_job_store_test.dart) — Updated `_CountingJobStore.transitionState` override to match the extended `DownloadJobStore` signature.
- [test/retry_policy_and_scheduler_test.dart](file:///C:/Users/advai/.gemini/antigravity/scratch/Music-Research/Looper/test/retry_policy_and_scheduler_test.dart) — Added 6 unit and real-Isar integration tests for Stage 5C.

---

## 3. Failure Classification & Retry Policy

### 3.1 `FailureClassifier`
- **Transient (retryable):** `SocketException` (`network`), `TimeoutException` (`timeout`), `http.ClientException` (`http_client`), `OpenSubsonicHttpException` with `isPermanent == false` (`408`, `429`, `5xx`, `http_transient`), and recoverable `OpenSubsonicUnexpectedResponseException`.
- **Permanent (never retried):** `DownloadCancelledException` (`cancelled`), `FlacIntegrityException` (`flac_integrity`), `OpenSubsonicAuthException` (`401`/`403`), `OpenSubsonicNotFoundException` (`404`/`410`), `OpenSubsonicFormatException` (`unsupported_format`), `OpenSubsonicStorageException` (`storage`), `OpenSubsonicVersionException` / `OpenSubsonicProtocolException`, non-retryable `4xx`, and unknown errors.

### 3.2 `RetryPolicy`
- Defaults: `maxRetries = 5`, `initialDelay = 2s`, `maxDelay = 5m`, `maxRetryAfter = 10m`, `startupStaggerStep = 350ms`, `jitterFactor = 0.25`.
- For 1-based `attempt`, computes `min(initialDelay * 2^(attempt - 1), maxDelay)` multiplied by symmetric jitter in `[1 - jitterFactor, 1 + jitterFactor]`, clamped to `[0, maxDelay]`.
- When `Retry-After` is provided by the server, clamps it to `[0, maxRetryAfter]` and uses `max(jitteredDelay, clampedRetryAfter)`.
- Returns `null` when `currentRetryCount >= maxRetries`, transitioning the job to permanent `failed`.

---

## 4. Persistence & Startup Recovery Behavior

- `DownloadJob` persists `retryCount`, `nextRetryAt`, `lastFailureClass`, `failureReason`, `downloadedBytes`, `expectedBytes`, `etag`, `lastModified`, and `epoch`.
- On startup (`recoverPersistedLosslessJobs()`):
  - `recoverInterruptedJobs()` reconciles `.partial` byte counts for `retrying` jobs against disk without resetting them to `queued` prematurely.
  - **Due retries** (`nextRetryAt == null || !nextRetryAt.isAfter(now)`): the first due job queues immediately, and any additional due jobs are staggered by `startupStaggerStep * dueRetryCount` to prevent a startup retry storm.
  - **Future retries** (`nextRetryAt.isAfter(now)`): remain in `DownloadStatus.retrying` with a single `Timer` scheduled for `nextRetryAt.difference(now)`.
  - Resumed attempts reuse Stage 5B `Range` / `If-Range` / `ETag` / `Last-Modified` validation and always pass through `FlacVerifier.verifyFile()` + Stage 5A.2 `reconcilingLibrary` before `Song` insertion and `completed`.

---

## 5. Verification Results & Baseline Comparison

- **`dart format`**: Clean on all changed files.
- **`flutter analyze`**: `No issues found! (ran in 7.6s)`
- **Stage 5C Targeted Tests (`73 passed, 0 failed`):**
  Command: `flutter test test/retry_policy_and_scheduler_test.dart test/http_flac_resume_test.dart test/open_subsonic_provider_test.dart test/download_job_store_test.dart test/isar_download_job_store_test.dart test/flac_verifier_test.dart`
  - New tests in `test/retry_policy_and_scheduler_test.dart` (6 passed, 0 failed):
    1. `classifies transient vs permanent failures accurately`
    2. `computes deterministic exponential backoff with jitter bounds, maxDelay, and Retry-After`
    3. `schedules retry on transient failure, preserves partial, resumes, and completes after FLAC verification`
    4. `does not retry after FLAC verification failure`
    5. `cancellation before scheduled retry invalidates timer and prevents duplicate or resurrected attempts`
    6. `restart recovery runs due retries and keeps future retries scheduled`
- **Full `flutter test` suite:**
  - Result: **157 passed, 9 failed** (`01:36 +157 -9: Some tests failed.`).
  - Compared against established baseline (**121 passed / 9 pre-existing failures**): **+36 new passing tests** across Stages 5A–5C, **0 new failures** introduced (all 9 failures are the pre-existing `home_skeletons_test.dart` x1, `queue_bottom_sheet_test.dart` x1, `fluid_player_horizontal_swipe_test.dart` x7).

---

## 6. Known Limitations & Unresolved Risks
- Retry timers are in-process (`dart:async` `Timer`); if the Android OS kills the app while backgrounded, scheduled retries resume on the next app startup via `recoverPersistedLosslessJobs()`. Background execution while the app is killed/suspended requires Stage 5D (`WorkManager` / Android foreground service).
- Real Android device/emulator testing with live Navidrome network interruptions has not yet been executed.
