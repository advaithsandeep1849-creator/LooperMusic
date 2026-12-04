# PHASE 5D.2A.4 — WORKMANAGER STOP, RESCHEDULING & RETRY OWNERSHIP AUDIT

**Repository:** `C:\Users\advai\.gemini\antigravity\scratch\Music-Research\Looper`  
**Milestone:** 5D.2a.4 (Design Only — No Source, Schema, Gradle, Manifest, or Test Edits)  
**WorkManager Version Verified:** `androidx.work:work-runtime-ktx:2.10.0` (`android/app/build.gradle.kts`)  
**Supersedes / Corrects:** `PHASE_5D_2A_3_WORKER_LIVENESS_HANDOFF_DESIGN.md`

---

## 1. Correct WorkManager 2.10.0 Stop-State Semantics

### Key Correction to Stage 5D.2a.3
Stage 5D.2a.3 incorrectly assumed that WorkManager transitions a worker to `WorkInfo.State.CANCELLED` on constraint loss and 10-minute execution timeouts, and proposed manually enqueuing a replacement request on `onStopped()`.  
Per AndroidX WorkManager 2.10.0 lifecycle semantics, **not all worker stops produce `CANCELLED`**: OS/constraint/timeout interruptions transition the **same** `WorkRequest` back to `WorkInfo.State.ENQUEUED` and WorkManager automatically reschedules it. Manually enqueuing in `onStopped()` would create duplicate/competing work.

### Complete WorkManager 2.10.0 Termination & State Matrix

| Cause | `onStopped()` Invoked? | `doWork()` Cancelled? | Resulting `WorkInfo.State` (and Subsequent State) | WorkManager Auto-Reschedules? | App Code Enqueues Another Request? |
| :--- | :--- | :--- | :--- | :--- | :--- |
| **1. Explicit `cancelUniqueWork` / `cancelWorkById`** | **Yes** (if `RUNNING`) | **Yes** (`CancellationException`; return `Result` ignored) | **`CANCELLED`** (terminal; `stopReason = STOP_REASON_CANCELLED_BY_APP`) | **No** | **No** (if user cancelled, `DownloadJob.status == cancelled` — never resurrect) |
| **2. Constraint loss** (e.g., `NetworkType.CONNECTED` lost) | **Yes** (`isStopped == true`) | **Yes** (`CancellationException`; return `Result` ignored) | **`ENQUEUED`** (same `WorkRequest` UUID; `stopReason = STOP_REASON_CONSTRAINT_CONNECTIVITY`) -> **`RUNNING`** when constraint returns | **Yes** (same `WorkRequest` UUID) | **No** (WorkManager already rescheduled it; worker only releases Isar `downloading -> queued`) |
| **3. Execution time limit** (~10 min standard worker without `setForeground`) | **Yes** (`isStopped == true`) | **Yes** (`CancellationException`; return `Result` ignored) | **`ENQUEUED`** (same `WorkRequest` UUID; `stopReason = STOP_REASON_TIMEOUT`) -> **`RUNNING`** | **Yes** (same `WorkRequest` UUID) | **No** (WorkManager already rescheduled it; worker only releases Isar `downloading -> queued`) |
| **4. OS process termination** (`SIGKILL` / OOM kill) | **No** | **No** (process dies immediately) | **`ENQUEUED`** on next WorkManager/JobScheduler wake (unless Force-Stopped) | **Yes** (except Force-Stop) | **Not in dead process**; on Force-Stop relaunch, UI startup recovery enqueues with `KEEP` |
| **5. Unhandled Kotlin exception in `doWork()`** | **No** | **No** (`CoroutineWorker` maps uncaught `Throwable` to `Result.failure()`) | **`FAILED`** (terminal) | **No** | **Only** via recovery if Isar is non-terminal (`queued` / stale `downloading`), using `APPEND_OR_REPLACE` |
| **6. Normal `Result.success()`** | **No** | **No** | **`SUCCEEDED`** (terminal for that `WorkRequest`; if chained, successor moves `BLOCKED -> ENQUEUED`) | **No** | **Only** if Dart persisted `status = retrying` (enqueued **before** returning `Result.success()` via `APPEND_OR_REPLACE`) |
| **7. Normal `Result.failure()`** | **No** | **No** | **`FAILED`** (terminal) | **No** | **No** (permanent failure persisted in Isar `status = failed`) |
| **8. WorkManager `Result.retry()`** | N/A | N/A | **`ENQUEUED`** (WorkManager backoff) | **Yes** | **Prohibited in Looper:** Looper never returns `Result.retry()`, so WorkManager backoff cannot fight Stage 5C `nextRetryAt` |

---

## 2. Single Rescheduling Authority

### Authority Split (Zero Overlap)
1. **WorkManager is the sole rescheduler** for OS/runtime interruptions of an active `WorkRequest` (`STOP_REASON_CONSTRAINT_*`, `STOP_REASON_TIMEOUT`, OS preemption, and non-Force-Stop process kill). Because WorkManager keeps the same `WorkRequest` in `ENQUEUED`, app code **never** enqueues from `onStopped()` or `CancellationException` handlers.
2. **App Code (`WorkManagerScheduler`) is the sole rescheduler** for:
   - **Stage 5C retries:** When `W1` catches a transient Dart error, persists `status = retrying` + `nextRetryAt`, clears ownership, and enqueues successor `W2` via `ExistingWorkPolicy.APPEND_OR_REPLACE` with `initialDelay = max(0, nextRetryAt - now)` **before** `W1` returns `Result.success()`.
   - **Startup / Force-Stop recovery:** `dbInitializerProvider` / `recoverInterruptedJobs` enqueues missing WorkRequests for `queued` or `retrying` jobs using `ExistingWorkPolicy.KEEP`.

### Rescheduling Guardrails & Transition Table
A stopped worker (`isStopping == true` or `CancellationException`) **never** enqueues a successor `WorkRequest`. Furthermore, before any Stage 5C retry enqueue executes, the worker must still hold valid `(expectedEpoch, expectedWorkerId)` ownership and Isar must confirm `status == retrying` (not `cancelled`).

| Termination Reason | Who Schedules Next Attempt? | Enqueue Policy | Prevented Failure Mode |
| :--- | :--- | :--- | :--- |
| User cancellation | **Nobody** | `cancelUniqueWork("flac:$jobId")` | Prevents resurrection of `cancelled` job |
| Constraint loss / 10-min limit | **WorkManager** (automatic) | None (same `WorkRequest` -> `ENQUEUED`) | Prevents duplicate chain behind `ENQUEUED` `W1` |
| Process death (OOM / `SIGKILL`) | **WorkManager** (automatic) | None (same `WorkRequest` -> `ENQUEUED`) | Prevents duplicate work on cold restart |
| Force-Stop + manual relaunch | **App Startup Recovery** | `ExistingWorkPolicy.KEEP` | Restores purged WorkManager schedule |
| Transient Dart failure (Stage 5C) | **Active owner `W1`** (pre-return) | `ExistingWorkPolicy.APPEND_OR_REPLACE` | Single chained `W2` (`BLOCKED` -> `ENQUEUED`) with exact `nextRetryAt` delay |
| Stale `W1` after `W2` owns job | **Nobody (`W1` rejected)** | None (`expectedEpoch`/`expectedWorkerId` fails) | Prevents `W1` from cancelling or replacing `W2` |
| Unhandled Kotlin crash in `doWork()` | **UI Recovery** (if non-terminal) | `ExistingWorkPolicy.APPEND_OR_REPLACE` | Recovers `FAILED` chain without `APPEND` poisoning |

---

## 3. Formalized `ActiveWorkerRegistry` Semantics

`ActiveWorkerRegistry` is an in-process `ConcurrentHashMap<String, ActiveWorkerHandle>` inside `LooperApplication`, keyed by `workerId` (`WorkerParameters.id.toString()`):

- **`isLive(workerId)`:** Returns `true` iff `workerId` is currently present in `ActiveWorkerRegistry`. Means `doWork()` is either actively running or unwinding its `NonCancellable` cleanup and has **not** exited `finally`.
- **`isStopping(workerId)`:** Returns `true` iff `workerId` is present in `ActiveWorkerRegistry` **and** `handle.isStopping == true` (set in `onStopped()` or upon coroutine cancellation).
- **Registration:** `FlacDownloadWorker.doWork()` registers `(workerId, jobId, isStopping = false)` **before** calling Dart `claimForExecution`.
- **Ownership Release & Unregistration Invariant:** `W1` **must remain registered (`isLive(W1) == true`)** until **all four** conditions are satisfied:
  1. Its HTTP stream is cancelled or completed.
  2. Its `.partial` file sink is flushed and closed (it can no longer write bytes).
  3. Its Isar ownership transition (`completed`, `failed`, `retrying`, `reconciling_library`, or `queued` release) commits — or `NonCancellable` cleanup logs an unrecoverable Isar failure and yields to recovery.
  4. Only in `doWork()`'s `finally` block **after** (1)–(3) complete does `W1` remove `W1` from `ActiveWorkerRegistry` and destroy its `FlutterEngine`.

### Behavior While `isLive == true && isStopping == true`
- **UI `recoverInterruptedJobs()`:** Sees `isLive(W1) == true` and **skips** the job so it never races `W1`'s sink flush/close or Isar release.
- **Successor `claimForExecution(W2)`:** WorkManager serializes `"flac:$jobId"` so `W2` normally starts only after `W1.doWork()` returns; if `W2` ever ran while `isLive(W1) == true`, `claimForExecution` returns `null` (rejects takeover until `W1` finishes closing `.partial` and unregisters).

---

## 4. Android Retry-Scheduler Ownership (Stage 5C Integration)

Inspecting `lib/features/online/data/online_downloader.dart` confirms Stage 5C currently uses in-memory `_retryTimers` (`dart:async` `Timer`) and `recoverPersistedLosslessJobs()`. To make WorkManager the **only** Android execution scheduler:

1. **Platform-Gated Retry Scheduler:**
   - **Desktop (Windows/macOS/Linux):** Unchanged — Dart `_retryTimers` and `recoverPersistedLosslessJobs()` continue to schedule and run retries.
   - **Android:** `_scheduleRetryTimer(...)` is **disabled** (`!Platform.isAndroid`). No Dart `Timer` may ever trigger a FLAC download on Android.
2. **Authoritative `nextRetryAt` in Isar:**
   - Stage 5C `RetryPolicy.computeNextRetryAt(...)` continues to compute and persist `nextRetryAt` and `lastFailureClass` in Isar.
   - WorkManager receives `initialDelay = max(0, nextRetryAt.difference(now))` purely as a wake-up trigger. When `W2` wakes, `claimForExecution(now: DateTime.now())` verifies `!job.nextRetryAt!.isAfter(effectiveNow)` in Isar before claiming and incrementing `retryCount`.
3. **Headless Worker Isolation:**
   - The headless Dart entrypoint (`flacBackgroundMain`) **must not** call `recoverPersistedLosslessJobs()` or initialize UI providers that start `_retryTimers`. It processes **only** the single `jobId` from `inputData` via `claimForExecution`.
4. **Restoring Persisted Retries After Process Death / Force-Stop:**
   - **Normal process death:** WorkManager persists `W2` (`ENQUEUED` with remaining delay) in its own DB and wakes `W2` at `nextRetryAt`.
   - **Force-Stop + manual relaunch:** `dbInitializerProvider` runs `recoverInterruptedJobs()`, reads all `queued` and `retrying` jobs from Isar, and calls `WorkManagerScheduler.ensureEnqueued(job)` (`ExistingWorkPolicy.KEEP`) using `initialDelay = max(0, job.nextRetryAt - now)` (or `0` if overdue).

---

## 5. Official AndroidX WorkManager 2.10.0 Documentation Verification

1. **`CoroutineWorker` & Cooperative Cancellation:** `CoroutineWorker.doWork()` runs on `Dispatchers.Default` (by default) and WorkManager automatically cancels the worker's coroutine `Job` when the worker is stopped (`CancellationException`), mapping uncaught non-cancellation exceptions to `Result.failure()`. *(Android Developers: `CoroutineWorker` & Threading in WorkManager)*
2. **`ListenableWorker.onStopped()` & Ignored `Result`:** When WorkManager stops a running worker (explicit cancel, constraint loss, or execution limit), it invokes `onStopped()` and **ignores any `Result` returned after the stop signal**. Cleanup must run cooperatively/under `NonCancellable`. *(Android Developers: `ListenableWorker.onStopped()` / Cancelling and stopping work)*
3. **10-Minute Execution Limit:** Standard background workers are subject to JobScheduler's ~10-minute execution limit (`STOP_REASON_TIMEOUT` in `WorkInfo.stopReason`, available since WorkManager 2.9.0). Long-running workers require `setForeground()`. *(Android Developers: Support for long-running workers & `WorkInfo.getStopReason()`)*
4. **Constraint Loss & Rescheduling:** When a required constraint (e.g., `NetworkType.CONNECTED`) is unmet during execution, WorkManager stops the worker (`onStopped()`), transitions the **same** `WorkRequest` back to `ENQUEUED` (not `CANCELLED`), and re-runs it when constraints are satisfied again. *(Android Developers: Work States & Constraints)*
5. **Unique Work & `ExistingWorkPolicy.APPEND_OR_REPLACE`:** `enqueueUniqueWork(name, APPEND_OR_REPLACE, request)` appends to an active/pending chain (`ENQUEUED`, `RUNNING`, `BLOCKED`), and replaces/starts a fresh chain only when the existing chain is `FAILED` or `CANCELLED` (unlike `APPEND`, which propagates `FAILED`/`CANCELLED` to dependents). *(Android Developers: `ExistingWorkPolicy.APPEND_OR_REPLACE`)*

---

## 6. Complete Lifecycle Matrix (Scenarios A–L)

| Scenario | WorkManager Action | Isar State Transition | Ownership & Epoch | `ActiveWorkerRegistry` | Retry Scheduling Owner | `.partial` File Behavior |
| :--- | :--- | :--- | :--- | :--- | :--- | :--- |
| **A. Normal completion** | `W1` returns `Result.success()` (`SUCCEEDED`) | `downloading -> verifying -> reconciling_library -> completed` | Cleared (`null`), `epoch++` per step | `W1` unregistered in `finally` after Isar `completed` | None | Renamed to `.flac`, verified, `Song` inserted |
| **B. User cancellation** | `cancelUniqueWork` -> `W1` `onStopped()` (`CANCELLED`) | `cancelJob`: `* -> cancelled` | Cleared (`null`), `epoch++` | `W1` `isStopping=true` -> closes sink -> unregisters | **Nobody** (never resurrected) | Deleted via `isSafePartialPath` |
| **C. Network constraint loss** | `W1` `onStopped()` (`STOP_REASON_CONSTRAINT_CONNECTIVITY`); `W1` -> **`ENQUEUED`** | `W1` (`NonCancellable`) releases `downloading -> queued` | Cleared (`null`), `epoch++` | `W1` `isStopping=true` -> closes sink -> releases Isar -> unregisters | **WorkManager** (auto-rescheduled `W1`) | Flushed/closed; preserved for Stage 5B `Range` resume |
| **D. Execution time limit (~10 min)** | `W1` `onStopped()` (`STOP_REASON_TIMEOUT`); `W1` -> **`ENQUEUED`** | `W1` (`NonCancellable`) releases `downloading -> queued` | Cleared (`null`), `epoch++` | `W1` `isStopping=true` -> closes sink -> releases Isar -> unregisters | **WorkManager** (auto-rescheduled `W1`) | Flushed/closed; preserved for Stage 5B `Range` resume |
| **E. Unhandled Kotlin exception** | `W1` fails -> **`FAILED`** | Remains `downloading` until recovery/reclaim | `W1` stays in Isar until recovery clears it; `epoch++` on recovery | `W1` unregistered in `finally` (`isLive(W1)` becomes `false`) | UI Recovery (`APPEND_OR_REPLACE`) | Preserved; byte-reconciled on recovery |
| **F. Dart/provider exception** | Transient: `W1` enqueues `W2` (`APPEND_OR_REPLACE`) & returns `Result.success()`. Permanent: `Result.success()` | Transient: `downloading -> retrying`. Permanent: `downloading -> failed` | Cleared (`null`), `epoch++` | `W1` closes sink, updates Isar, unregisters in `finally` | Transient: **`W1` pre-return** (`APPEND_OR_REPLACE` `W2`). Permanent: **None** | Preserved on `retrying`; deleted on `failed` |
| **G. Process death during transfer** | OS kills process; WorkManager resets `W1` -> **`ENQUEUED`** | Stays `downloading` (`oldBootId`) until next wake | `oldBootId != newBootId`; next wake sets `newBootId` or `null`, `epoch++` | Empty in new process | **WorkManager** (auto-rescheduled `W1`) | Preserved at last flushed offset; reconciled on wake |
| **H. Process death during finalization** | OS kills process during `reconciling_library` | `recoverInterruptedJobs` completes Stage 5A.2 reconciliation | `claimForExecution` skips `reconciling_library`; `epoch++` on finish | Empty in new process | None | Pre-rename: verified & renamed. Post-rename: `.flac` kept, idempotent `Song` |
| **I. Retry successor execution** | `W1` `SUCCEEDED`; `W2` `BLOCKED -> ENQUEUED -> RUNNING` | `W2` `claimForExecution`: `retrying -> downloading` | `activeWorkerId = W2`, `currentBootId`, `epoch++`, `retryCount++` | `W2` registered before `claimForExecution` | Already scheduled (`W2`) | Reconciled & resumed via Stage 5B |
| **J. Force-Stop & manual relaunch** | OS purges WorkManager tasks; relaunch `KEEP`-enqueues | `recoverInterruptedJobs` resets `downloading -> queued` | `oldBootId != newBootId` -> cleared, `epoch++` | Empty in new process | **App Startup Recovery** (`KEEP`) | Preserved; `downloadedBytes` reconciled |
| **K. WorkManager DB unavailable** | `WorkManager` query/enqueue throws/fails | Isar `writeTxn` still recovers/updates deterministically | Determined by Isar + `ActiveWorkerRegistry` | Normal `ActiveWorkerRegistry` tracking | Retried on next app resume / `dbInitializerProvider` | Preserved and reconciled normally |
| **L. UI startup during worker cleanup** | `W1` unwinding `onStopped()` | UI `recoverInterruptedJobs` **skips** `job` | `W1` still owns Isar until `NonCancellable` release finishes | `isLive(W1) == true && isStopping(W1) == true` | WorkManager (if constraint/timeout) or `W1` (if `retrying`) | `W1` closes sink exclusively; zero UI interference |

---

## 7. Final Recommendation

1. **Final Ownership Protocol:**
   - **Persisted Isar Lease (`activeWorkerId`, `activeProcessBootId`, `claimedAt`) + `epoch` CAS + In-Process `ActiveWorkerRegistry` (`isLive`, `isStopping`)**.
   - A worker holds `isLive == true` until its HTTP stream is closed, `.partial` sink is flushed/closed, and Isar ownership is released in `NonCancellable` cleanup before `finally` unregisters it.
2. **Final Scheduling Protocol:**
   - **WorkManager** is the sole rescheduler for OS/constraint/timeout/crash interruptions (zero manual enqueue in `onStopped()`).
   - **App Code** (`APPEND_OR_REPLACE` pre-return for Stage 5C `retrying`; `KEEP` at UI startup for Force-Stop/missing tasks) is the sole scheduler for application retries and relaunch recovery.
   - **Never** return `Result.retry()`. **Disable** Dart `_retryTimers` on Android (`!Platform.isAndroid`).
3. **Required Schema Changes (`DownloadJob` in `lib/features/library/domain/models/models.dart`):**
   - `String? activeWorkerId;`
   - `String? activeProcessBootId;`
   - `DateTime? claimedAt;`
4. **Required Android Tests:**
   - `TestListenableWorkerBuilder` / WorkManager instrumented tests verifying `onStopped()` (`STOP_REASON_CONSTRAINT_CONNECTIVITY`, `STOP_REASON_TIMEOUT`, `STOP_REASON_CANCELLED_BY_APP`) transitions `WorkInfo.State` to `ENQUEUED` vs `CANCELLED` without duplicate manual enqueues.
   - On-device tests for `ActiveWorkerRegistry` (`isStopping == true` during UI startup), `APPEND_OR_REPLACE` retry successor execution, `adb shell am kill` during transfer/finalization, and Force-Stop + relaunch recovery.
5. **Remaining Limitations:**
   - Single-process assumption (`MainActivity` and `FlacDownloadWorker` in `com.looper.music`).
   - Standard 10-minute background limit per uninterrupted `WorkRequest` segment unless `setForeground()` is added later (however, WorkManager auto-reschedules `ENQUEUED` and Stage 5B resumes seamlessly).
   - Force-Stop prevents background execution until manual app launch.
6. **Explicit Stage 5D.2b Acceptance Criteria:**
   - All Windows/Desktop Isar concurrency, stale-worker rejection, and `isWorkerLive` tests pass.
   - All Android instrumented/on-device tests pass on real Android hardware/emulator (requires JDK 17 + Android SDK `platforms;android-37` + `ndk;28.2.13676358` + `adb`) with zero duplicate `.partial` writers, zero duplicate WorkRequests on `onStopped()`, zero stuck `downloading` jobs, zero resurrected `cancelled` jobs, and verified `.flac` playback.
