# PHASE 5C.1 — RETRY SAFETY AUDIT REPORT

**Repository:** `C:\Users\advai\.gemini\antigravity\scratch\Music-Research\Looper`  
**Milestone:** 5C.1 (Retry Safety Audit)  
**Scope:** Audit & hardening of Stage 5C retry scheduling, `Retry-After` parsing, failure classification, `retryCount` accounting, cancellation, and Isar persistence. No Stage 5D (`WorkManager` / foreground service) or YouTube Music changes were made.

---

## 1. Exact Source Findings & Fixes Applied

### 1.1 Retry Count Increment Timing (Fix Applied)
- **Audit Finding:** In Stage 5C, `DownloadsNotifier._executeDownload` (`lib/features/online/data/online_downloader.dart`) incremented `retryCount` (`persistedRetryCount + 1`) **when scheduling** `DownloadJobStatus.retrying`. If the app crashed, restarted, or the user cancelled before the scheduled retry timer actually fired, `retryCount` was already incremented even though the retry attempt never started.
- **Fix Applied:**
  - In `online_downloader.dart` (`L754–770`, `L1042–1075`): `retryCount` is no longer incremented during `retrying` scheduling, queue insertion, or startup recovery. Instead, `_executeDownload` checks `final isStartingRetry = initialJob?.status == DownloadJobStatus.retrying;` and increments `retryCount` (`(initialJob?.retryCount ?? 0) + 1`) **only when the retry attempt actually starts** (persisted in `transitionLossless(DownloadJobStatus.downloading, retryCount: ...)`).
  - Verified `maxRetries` cannot be exceeded: with `maxRetries = 2`, initial attempt (`retryCount = 0`) + 2 retry attempts (`retryCount = 1`, then `retryCount = 2`) run (`3` total attempts), and on the 3rd failure `computeNextRetryAt(currentRetryCount: 2)` returns `null`, transitioning to permanent `failed` with `nextRetryAt = null`.

### 1.2 Malformed Protocol Responses Classification (Fix Applied)
- **Audit Finding:** `OpenSubsonicUnexpectedResponseException` (`lib/features/online/data/open_subsonic_client.dart`) defaulted to `isPermanent = false`, causing `FailureClassifier.classify` (`lib/features/online/data/retry_policy.dart`) to treat malformed protocol responses, HTML/JSON error payloads, empty audio responses, and inconsistent `Content-Range`/`Content-Length` headers as transient/retryable.
- **Fix Applied:** Changed `OpenSubsonicUnexpectedResponseException` (`open_subsonic_client.dart` `L75`) to default to `isPermanent = true`. Malformed protocol responses, `FormatException`, `FlacIntegrityException`, `OpenSubsonicFormatException`, `OpenSubsonicAuthException`, `OpenSubsonicNotFoundException`, and unknown exceptions (`StateError`, etc.) are all classified as permanent (`isTransient: false`), clear `nextRetryAt`, and never leave stale timers active.

### 1.3 Timer & Startup Durability (Verified)
- Persisted `nextRetryAt` is authoritative across restarts: `recoverInterruptedJobs()` preserves `retrying` jobs without altering `nextRetryAt` or `retryCount`, while reconciling `.partial` bytes against disk.
- `_startupRecoveryFuture` ensures concurrent `recoverPersistedLosslessJobs()` calls share a single execution and reconstruct at most one timer or queued attempt per job.
- Due retries (`nextRetryAt == null || !nextRetryAt.isAfter(now)`) queue/stagger via `startupStaggerStep`; future retries (`nextRetryAt.isAfter(now)`) schedule a single `Timer`.

### 1.4 `Retry-After` Bounds & Jitter Ordering (Verified)
- `OpenSubsonicHttpException.parseRetryAfter` (`open_subsonic_client.dart` `L48–68`) handles integer seconds (clamping negative/zero to `Duration.zero`), HTTP-date (`HttpDate.parse` UTC), past dates (`Duration.zero`), and malformed headers (`null`).
- `RetryPolicy.computeDelay` (`retry_policy.dart` `L135–160`) applies symmetric jitter *before* comparing with `Retry-After` (capped at `maxRetryAfter`), ensuring jitter never causes the client to retry earlier than a valid server-requested `Retry-After` delay.

### 1.5 Cancellation, Concurrency & Persistence (Verified)
- `cancel(id)`, `cancelAll()`, and `ref.onDispose` cancel active `_retryTimers`.
- `_scheduleRetryTimer` checks `item.status == DownloadStatus.retrying`, `!_active.contains(id)`, and `_losslessEpochs[id] == expectedEpoch` before re-queueing, preventing stale timers or cancel/re-enqueue races from resurrecting cancelled jobs.
- Older `DownloadJob` records with null `nextRetryAt` / `lastFailureClass` recover safely as due retries (`nextRetryAt == null`).
- Confirmed no Isar `writeTxn` is held open during network transfers or retry `Timer` delays.

---

## 2. Changed Files
- [lib/features/online/data/open_subsonic_client.dart](file:///C:/Users/advai/.gemini/antigravity/scratch/Music-Research/Looper/lib/features/online/data/open_subsonic_client.dart)
- [lib/features/online/data/online_downloader.dart](file:///C:/Users/advai/.gemini/antigravity/scratch/Music-Research/Looper/lib/features/online/data/online_downloader.dart)
- [test/retry_policy_and_scheduler_test.dart](file:///C:/Users/advai/.gemini/antigravity/scratch/Music-Research/Looper/test/retry_policy_and_scheduler_test.dart)

---

## 3. Verification Results & Baseline Comparison

- **`dart format`**: Clean on all changed files.
- **`flutter analyze`**: `No issues found! (ran in 13.1s)`
- **Stage 5C.1 Targeted Tests (`75 passed, 0 failed`):**
  - Command: `flutter test test/retry_policy_and_scheduler_test.dart test/http_flac_resume_test.dart test/open_subsonic_provider_test.dart test/download_job_store_test.dart test/isar_download_job_store_test.dart test/flac_verifier_test.dart`
  - New regression tests added in `test/retry_policy_and_scheduler_test.dart`:
    - `Stage 5C.1: malformed protocol responses and unknown exceptions are permanent, and Retry-After edge cases are bounded`
    - `Stage 5C.1: retryCount increments only when retry attempt starts and maxRetries is never exceeded`
- **Full `flutter test` suite:**
  - Result: **159 passed, 9 failed** (`01:43 +159 -9: Some tests failed.`).
  - Compared against established baseline (**121 passed / 9 pre-existing failures**): **+38 new passing tests** across Stages 5A–5C.1, **0 new failures** introduced (all 9 failures are the pre-existing `home_skeletons_test.dart` x1, `queue_bottom_sheet_test.dart` x1, `fluid_player_horizontal_swipe_test.dart` x7).

---

## 4. Unresolved Risks
- Scheduled retries rely on in-process `dart:async` `Timer`s; if the OS kills the process while backgrounded, pending retries resume on next app launch via `recoverPersistedLosslessJobs()` until Stage 5D (`WorkManager` / Android foreground service) is implemented.
- Live Android emulator/device testing against a real Navidrome server remains to be run.
