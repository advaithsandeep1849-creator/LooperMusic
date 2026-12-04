# PHASE 5D.2A.6 — CANCELLATION, EXECUTOR ISOLATION & RETRY RECOVERY AUDIT

**Repository:** `C:\Users\advai\.gemini\antigravity\scratch\Music-Research\Looper`  
**Milestone:** 5D.2a.6 (Design Only — No Source Code, Schema, Gradle, Manifest, or Test Edits)  
**WorkManager Version:** `androidx.work:work-runtime-ktx:2.10.0` (`android/app/build.gradle.kts`)  
**Inputs:** `PHASE_5D_2A_5_HANDOFF_CRASH_CONSISTENCY_AUDIT.md`, `lib/features/online/data/online_downloader.dart`, `lib/main.dart`

---

## 1. Cancellation & Partial-File Ownership

### Core Invariants
1. **UI cancellation (`cancel(jobId)`)** immediately commits `cancelJob(jobId)` in `Isar.writeTxn` (`status = cancelled`, `nextRetryAt = null`, clears `activeWorkerId`/`activeProcessBootId`/`claimedAt`, increments `epoch++`), cancels any desktop `_retryTimers`, and on Android calls `WorkManager.cancelUniqueWork("flac:$jobId")`.
2. **UI code NEVER deletes `.partial` directly while a worker may be live:** If `ActiveWorkerRegistry.isLiveForJob(jobId)` is `true` (whether running or `isStopping == true`), UI leaves `.partial` untouched and lets the unwinding worker delete it after closing its sink.
3. **Live worker shutdown order:** `W1` detects cancellation (`CancellationToken` from `onStopped()` or Isar `status == cancelled` / `epoch` mismatch), stops accepting chunks, cancels the HTTP stream, flushes/closes its `IOSink` (`await sink.close()`), **then** deletes `.partial` (only if `isSafePartialPath(path)` and `status == cancelled`), **then** unregisters from `ActiveWorkerRegistry` and unlocks `jobMutex(jobId)`.
4. **Recovery cleanup:** `recoverInterruptedJobs()` / `cleanupOrphanPartials()` may delete an orphaned/cancelled `.partial` **only** after proving: (a) `ActiveWorkerRegistry.isLiveForJob(jobId) == false` (if same `processBootId`) or `oldBootId != currentBootId`, and (b) `job.status` is `cancelled` / `failed` / absent, never `reconciling_library` or `downloading` with a live owner.
5. **Stale worker guard:** Every Isar mutation and file rename/delete/truncate checks `(expectedWorkerId == W1, expectedEpoch == E)` inside `Isar.writeTxn` (or before file ops after closing sink); any mismatch aborts immediately.

### Cancellation by Lifecycle Stage

| Stage | Cancellation Behavior | Partial File & Library Outcome |
| :--- | :--- | :--- |
| **Before `claimForExecution`** | `cancelJob` sets `cancelled` (`epoch++`) & calls `cancelUniqueWork`. If `W1` starts anyway, `claimForExecution` sees `status == cancelled` and returns `null`. | No `.partial` created or touched; `W1` exits immediately (`Result.success()`). |
| **During HTTP connection / metadata resolution** | `CancellationToken` aborts `HttpClientRequest` / `resolveMatch`; no sink opened yet. | No `.partial` written (if pre-existing `.partial` from earlier attempt, deleted only by `W1` or post-exit recovery once `isLive == false`). |
| **During active transfer** | `cancelUniqueWork` triggers `onStopped()` + `CancellationToken`; `W1` stops loop, aborts HTTP stream, **closes `IOSink` first**, verifies Isar `status == cancelled`, deletes `.partial` (`isSafePartialPath`), exits `ActiveWorkerRegistry`, unlocks `Mutex`. | `.partial` deleted cleanly after sink close; `Song` untouched. |
| **During FLAC verification (`verifying`)** | `FlacVerifier.verifyFile()` checks `cancelToken`; if cancelled before `reconciling_library`, `W1` aborts without entering `reconciling_library`, deletes `.partial`. | `.partial` deleted; `Song` untouched. |
| **During library reconciliation (`reconciling_library`)** | `cancelJob(jobId)` **does not cancel** `reconciling_library` or `completed` (Stage 5A.2 rule: returns current `epoch` without changing status). | `.flac` finalization and idempotent `Song` insertion finish normally. |

---

## 2. Android Executor Isolation

Auditing `lib/main.dart` and `lib/features/online/data/online_downloader.dart` reveals three paths that currently start FLAC downloads in-process:

1. **`lib/main.dart` (lines 40, 51):** Calls `ref.read(downloadsProvider.notifier).recoverPersistedLosslessJobs()` on app startup and resume.
2. **`OnlineDownloader.enqueueLossless()` (lines 249–250):** Persists `DownloadJob` in Isar, adds `jobId` to `_queue`, and calls `_pumpQueue()`.
3. **`OnlineDownloader._recoverPersistedLosslessJobsInternal()` & `_scheduleRetryTimer()` (lines 285–408):** Enqueues `queued`/`due retrying` jobs into `_queue` -> `_pumpQueue()` and schedules Dart `Timer`s (`_retryTimers`) for future retries.

### Enforced Android Boundary (UI vs. WorkManager)
- **Desktop (Windows/macOS/Linux):** Unchanged — `_queue`, `_pumpQueue()`, `_retryTimers`, and `recoverPersistedLosslessJobs()` continue to execute FLAC jobs directly.
- **Android UI Isolate (`MainActivity`):**
  - **Allowed:** `enqueueLossless()` (persists `DownloadJob` + calls `WorkManagerScheduler.enqueueUnique(jobId, KEEP)`), `cancel(jobId)` (`cancelJob` + `cancelUniqueWork`), observing Isar `DownloadJob` state, and `recoverPersistedLosslessJobs()` **recovery-only** mode.
  - **Prohibited on Android (`!Platform.isAndroid` guard):**
    - `enqueueLossless()` **never** adds FLAC jobs to `_queue` or calls `_pumpQueue()`.
    - `recoverPersistedLosslessJobs()` **never** adds FLAC jobs to `_queue`, **never** calls `_pumpQueue()`, and **never** calls `_scheduleRetryTimer()`. It only: (1) reconciles `reconciling_library` jobs, (2) resets stale `downloading`/`verifying` jobs where `ActiveWorkerRegistry.isLiveForJob(jobId) == false` (and `oldBootId != currentBootId` or same-process dead), (3) safely cleans orphan `.partial`s excluding live/active jobs, and (4) calls `WorkManagerScheduler.ensureEnqueued(job)` (`KEEP`).
    - `_scheduleRetryTimer()` is a **no-op on Android**.
  - *(Note: Non-lossless `OnlineDownloader.enqueue(OnlineSong)` remains separate from `_losslessJobFlag`.)*
- **Headless Worker Isolate (`flacBackgroundMain`):**
  - Does **not** boot UI providers, does **not** call `recoverPersistedLosslessJobs()`, does **not** start `_retryTimers` or `_pumpQueue()`.
  - Processes **strictly** the single `jobId` passed in `WorkerParameters.inputData` after acquiring `jobMutex(jobId)` and winning `claimForExecution`.

---

## 3. Durable Retry Enqueue Recovery

| Failure / Edge Case | What Happens & How `nextRetryAt` Is Preserved |
| :--- | :--- |
| **1. Isar commits `retrying` (`nextRetryAt = T`), WorkManager enqueue fails** | `W1` catches the enqueue exception, logs it, and returns `Result.failure()` (leaving Isar `retrying`, `nextRetryAt = T`, ownership `null`). Recovery (on app resume / next startup) sees `status == retrying` with no `ENQUEUED`/`RUNNING`/`BLOCKED` `WorkInfo` and enqueues `W2` via `KEEP` with `initialDelay = max(0, T - now)`. |
| **2. WorkManager `APPEND_OR_REPLACE` succeeds, process dies before `W1` returns `Result.success()`** | WorkManager DB holds `W1` (`RUNNING` -> reset to `ENQUEUED` on wake) and `W2` (`BLOCKED` behind `W1`). When `W1` re-runs and sees Isar `status == retrying`: if `now < T`, `W1` **does NOT claim early** and returns `Result.success()`, unblocking `W2` to wait for `T`; if `now >= T`, `W1` claims and executes (`retryCount++`), and `W2` later exits as a no-op. |
| **3. WorkManager DB temporarily unavailable** | Isar `writeTxn` (`retrying` + `nextRetryAt = T`) still commits. `workManagerSyncPending = true` is flagged in memory; `AppLifecycleState.resumed` and `dbInitializerProvider` retry `ensureEnqueued(KEEP)` with `initialDelay = max(0, T - now)`. |
| **4. App remains open after enqueue failure** | Because `enqueueLossless` / `WorkManagerScheduler` failed while UI is open, `AppLifecycleState.resumed` or a periodic/user-triggered sync **only** calls `ensureEnqueued(KEEP)` to reconcile missing WorkManager requests — never executing via Dart timers (`nextRetryAt` stays authoritative in Isar). |
| **5. `nextRetryAt` passes while app is not running** | If `W2` was enqueued in WorkManager, WorkManager wakes `W2` at/after `T` (`initialDelay` elapsed + `NetworkType.CONNECTED`). If `W2` was missing (enqueue failed or Force-Stop), next app launch sees `now >= T`, enqueues with `initialDelay = 0` (`KEEP`), and `claimForExecution` verifies `!nextRetryAt.isAfter(now)` before starting. |

---

## 4. Retry-Chain Timing Verification (`W1` / `W2` `APPEND_OR_REPLACE`)

Per AndroidX WorkManager documentation (`https://developer.android.com/develop/background-work/background-tasks/persistent/how-to/manage-work` and `ExistingWorkPolicy`):
- When `W1` (`RUNNING`) enqueues `W2` with `ExistingWorkPolicy.APPEND_OR_REPLACE` and `setInitialDelay(D)`, `W2` enters **`BLOCKED`** while `W1` is `RUNNING` (or `ENQUEUED` after an interruption).
- **When `setInitialDelay(D)` starts counting:** Official WorkManager chaining semantics state that a dependent `WorkRequest` remains `BLOCKED` until its predecessor returns `Result.success()`, at which point `W2` transitions `BLOCKED -> ENQUEUED` and begins waiting for its `initialDelay` + constraints.
- **If `W1` is interrupted (`onStopped`) and re-executed:**
  - If `W1` finishes **before `nextRetryAt` (`now < T`)**: `W1` sees `retrying` with `T > now`, returns `Result.success()` without claiming, and `W2` transitions `BLOCKED -> ENQUEUED`. **Important timing nuance:** If `D` was computed when `W1` originally failed, and `W1` was delayed before returning `Result.success()`, `W2`'s remaining `initialDelay` could fire slightly *after* `T` (never *before* `T` if `D = T - failTime`), OR if `W1` wakes **after `nextRetryAt` (`now >= T`)**: `W1` itself claims `retrying -> downloading` (`retryCount++`) and executes immediately without waiting for `W2`'s delay, and `W2` becomes a clean no-op!
- **Must be verified via WorkManager 2.10.0 instrumented tests:** Whether `setInitialDelay(D)` on a `BLOCKED` successor in `WorkManager 2.10.0` is measured from `enqueueUniqueWork()` time or from `BLOCKED -> ENQUEUED` unblock time (and exact `WorkInfo.State` transitions when `W1` is interrupted mid-chain).

---

## 5. Mutex & Cleanup Failure Policy

**Invariant:** Never allow a timeout to transfer file ownership while `W1` might still hold an open writable handle to `.partial`.

| Cleanup Condition | Exact Policy |
| :--- | :--- |
| **1. Cleanup completes normally** | `W1` cancels HTTP stream, closes `IOSink` (`await sink.close()`), releases/updates Isar (`completed`/`retrying`/`failed`/`queued`), calls `FlutterEngine.destroy()`, removes `W1` from `ActiveWorkerRegistry`, and unlocks `jobMutex(jobId)`. `W2` may then acquire `jobMutex(jobId)` and claim. |
| **2. HTTP cancellation hangs** | `W1` stops reading/writing immediately (`cancelToken`), closes/aborts `HttpClient` (`close(force: true)`), and **closes `IOSink` independently of waiting on socket teardown**. If `sink.close()` succeeds, `W1` can no longer write bytes; if `sink.close()` has not completed, `W1` **keeps `jobMutex(jobId)` locked** — `W2` is blocked indefinitely (no timeout-based ownership transfer). |
| **3. `IOSink` cannot close (throws or hangs)** | `W1` does **not** unlock `jobMutex(jobId)` and does **not** remove `W1` from `ActiveWorkerRegistry` (or marks `handle.unclosedSink = true` permanently for the process lifetime). `W2` cannot open `.partial` in this OS process; only OS process death (`SIGKILL`) releases the kernel file descriptor, after which `oldBootId != newBootId` safely recovers. |
| **4. Isar ownership release fails** | **Only if** HTTP stream is cancelled AND `sink.close()` **already succeeded** (so `W1` cannot write to `.partial`), `W1` logs the Isar error, destroys `FlutterEngine`, removes `W1` from `ActiveWorkerRegistry`, and unlocks `jobMutex(jobId)`. Because `isLive(W1)` is now `false`, `W2` or UI recovery safely reclaims the stale `downloading` row in `Isar.writeTxn`. |
| **5. `FlutterEngine.destroy()` fails** | If `sink.close()` already succeeded, `finally` logs the `destroy()` exception, removes `W1` from `ActiveWorkerRegistry`, and unlocks `jobMutex(jobId)`. If `sink.close()` was not confirmed, `jobMutex(jobId)` remains locked. |

---

## 6. Tests & Acceptance Criteria

### A. Windows Concurrency & Logic Tests (Real Isar, Fast)
1. **Cancellation at every stage:** Before claim, during connection/transfer (`cancelJob` + `CancellationToken`), during `verifying`, and attempting `cancelJob` during `reconciling_library` (must complete library insertion, never delete `.flac`).
2. **UI recovery vs live worker:** `isLive == true` (including `isStopping == true`) prevents `recoverInterruptedJobs` and `cleanupOrphanPartials` from touching `.partial`.
3. **Android executor isolation unit test:** Verify platform/scheduler abstraction ensures no `_queue` / `_pumpQueue()` / `_retryTimers` execution when Android WorkManager mode is active, while Desktop behavior remains 100% intact.
4. **Durable retry recovery:** Simulate Isar `retrying` with missing WorkManager task (enqueue failure), early wake (`now < nextRetryAt`), and overdue wake (`now >= nextRetryAt`).
5. **Stale `(workerId, epoch)` file/Isar guard:** Verify `W1` cannot delete, truncate, rename, or transition after `W2` claims.

### B. Android Instrumented & On-Device Tests (JDK 17 + Android SDK + Device/Emulator)
1. **Cancellation during active transfer:** Cancel from UI mid-stream; verify `W1` closes sink before deleting `.partial`, `WorkInfo` becomes `CANCELLED`, and job is never resurrected.
2. **Executor isolation on Android:** Launch `MainActivity` with `queued` and `retrying` jobs; verify Dart `_retryTimers` and `_pumpQueue()` do NOT run and only `FlacDownloadWorker` executes downloads.
3. **Retry-chain timing (`APPEND_OR_REPLACE`):** Measure `setInitialDelay` behavior on `BLOCKED -> ENQUEUED` in WorkManager 2.10.0, including interrupting `W1` before `Result.success()`.
4. **Cleanup mutex & sink-close guarantee:** Overlap replacement worker `W2` while `W1` is unwinding `NonCancellable` cleanup; verify `W2` blocks on `jobMutex(jobId)` until `W1` closes `.partial`.
5. **Process kill & Force-Stop recovery:** `adb shell am kill` mid-transfer and mid-`reconciling_library`, plus Force-Stop + manual relaunch.

### C. Stage 5D.2b Acceptance Criteria
Stage 5D.2b is complete only when:
- All Stage 5A.2, 5B.1, 5C.1, and Stage 5D.2a.6 Windows tests pass.
- All Android instrumented/on-device tests pass on real Android hardware or emulator with single-writer `.partial` safety, zero UI/background double execution, zero lost retries, and verified `.flac` playback.

**Stopped for review. No source code, schema, Gradle, manifest, or test files were modified.**
