# PHASE 5D.2A.5 — WORKMANAGER HANDOFF & CRASH-CONSISTENCY DESIGN AUDIT

**Repository:** `C:\Users\advai\.gemini\antigravity\scratch\Music-Research\Looper`  
**Milestone:** 5D.2a.5 (Design Only — No Source Code, Schema, Gradle, Manifest, or Test Edits)  
**WorkManager Version:** `androidx.work:work-runtime-ktx:2.10.0` (`android/app/build.gradle.kts`)  
**Inputs:** `PHASE_5D_2A_4_STOP_RESCHEDULING_RETRY_AUDIT.md`, `PHASE_5D_2A_3_WORKER_LIVENESS_HANDOFF_DESIGN.md`

---

## 1. WorkManager Interruption & Cleanup Race

### Can WorkManager Start a Replacement Execution While `W1` Is Still Unwinding?
**Yes.** In AndroidX WorkManager `2.10.0`, `CoroutineWorker.startWork()` bridges `doWork()` to a `ListenableFuture<Result>`. When WorkManager stops a worker (`interrupt()`), it cancels the `ListenableFuture` and calls `onStopped()`. Cancelling that future signals interruption to WorkManager **before** `doWork()`'s `finally` / `withContext(NonCancellable)` block finishes closing the Dart HTTP stream, flushing/closing the `.partial` file sink, releasing Isar ownership, and calling `FlutterEngine.destroy()`.

If WorkManager schedules a replacement or rescheduled execution (`W2`, or re-run of `W1`) immediately afterward in the same OS process, `W2.doWork()` can enter before `W1`'s `NonCancellable` cleanup completes. Unique-work serialization alone does **not** guarantee `W1`'s Dart stream, file sink, and `FlutterEngine` have finished tearing down.

### Enforceable Protocol Preventing Simultaneous `.partial` Writers
1. **Per-`jobId` Coroutine `Mutex` (`LooperApplication.jobMutex(jobId)`):**
   - `FlacDownloadWorker.doWork()` acquires `jobMutex(jobId)` **before** registering in `ActiveWorkerRegistry`, starting `FlutterEngine`, calling `claimForExecution`, or opening `.partial`.
   - `W1` holds `jobMutex(jobId)` across its entire execution **and** its `withContext(NonCancellable)` cleanup, releasing `jobMutex(jobId)` **only after**: (a) Dart `CancellationToken` aborts the HTTP stream, (b) `.partial` sink is flushed and closed, (c) Isar ownership is released, (d) `FlutterEngine.destroy()` finishes, and (e) `W1` is removed from `ActiveWorkerRegistry`.
   - Any overlapping `W2.doWork()` in the same process **suspends on `jobMutex(jobId)`** until `W1` has completely closed `.partial` and exited.
2. **Isar `claimForExecution` Guard:**
   - Inside `Isar.writeTxn`, `claimForExecution` also checks `isWorkerLiveForJob(jobId)` when `activeProcessBootId == currentProcessBootId`; if `true`, it returns `null`.
3. **Single-Writer Token:**
   - Only the worker holding the committed Isar `(activeWorkerId, epoch)` lease and `jobMutex(jobId)` may open `.partial` for writing.

---

## 2. Durable Retry Handoff (Crash-Window Analysis)

To eliminate the window between transitioning to `retrying` and releasing ownership, **Steps 2 and 3 are combined into a single atomic `Isar.writeTxn`**:
1. `W1` receives a transient failure.
2. **Atomic `Isar.writeTxn`:** `transitionState(jobId, expectedEpoch: E, expectedWorkerId: W1, toStatus: retrying, nextRetryAt: T, clearOwnership: true)` persists `retrying` + `nextRetryAt`, clears `activeWorkerId`/`activeProcessBootId`/`claimedAt`, and increments `epoch = E + 1`.
3. `W1` enqueues `W2` via `enqueueUniqueWork("flac:$jobId", ExistingWorkPolicy.APPEND_OR_REPLACE, W2)` with `initialDelay = max(0, T - now)`.
4. `W1` returns `Result.success()`.

### Crash & Failure Windows

| Failure Point | Observable State | Recovery & Duplicate Prevention |
| :--- | :--- | :--- |
| **Crash after Step 1 (before Step 2)** | Isar still `downloading` (`oldBootId`, `W1`). | Next wake (`oldBootId != newBootId`) recovers `downloading -> queued` without incrementing `retryCount`, reconciles `.partial`, and resumes via Stage 5B. |
| **Crash or enqueue failure after Step 2 (before Step 3)** | Isar is `retrying` (`nextRetryAt = T`, ownership `null`), **no `W2` in WorkManager**. | If `enqueueUniqueWork` throws while `W1` is alive, `W1` returns `Result.failure()` (leaving Isar `retrying`). On next app launch, startup recovery sees Isar `retrying` with no `ENQUEUED`/`RUNNING`/`BLOCKED` `WorkInfo` and enqueues `W2` via `KEEP` (`initialDelay = max(0, T - now)`). |
| **Crash after Step 3 (before Step 4 — between `APPEND_OR_REPLACE` and `Result.success()`)** | WorkManager DB has `W1` (`RUNNING` -> reset to `ENQUEUED` by WorkManager on wake) and `W2` (`BLOCKED` behind `W1`). Isar is `retrying` (`nextRetryAt = T`, ownership `null`). | **Crucial rule when `W1` re-runs and sees `status == retrying`:**<br>- If `now < nextRetryAt`: `W1` **must NOT** claim early; `W1` returns `Result.success()`, unblocking `W2` into `ENQUEUED` to wait for `initialDelay`.<br>- If `now >= nextRetryAt`: `W1` claims `retrying -> downloading` (`retryCount++`) and executes; when `W2` later unblocks, `W2` sees `completed` or live `W1` and exits immediately as `Result.success()` (no-op). |

### How Startup Recovery Determines Successor Status
Startup recovery queries `WorkManager.getWorkInfosForUniqueWork("flac:$jobId")`:
- **Any `ENQUEUED` or `BLOCKED` entry:** Successor exists and is pending -> **do nothing**.
- **Any `RUNNING` entry:** Check `ActiveWorkerRegistry.isLiveForJob(jobId)`: if `true`, live -> **do nothing**; if `false`, stale `WorkDatabase` row from a dead process (see Section 3).
- **Empty list or all entries terminal (`SUCCEEDED`, `FAILED`, `CANCELLED`):** Successor is missing -> enqueue via `ExistingWorkPolicy.KEEP` with `initialDelay = max(0, nextRetryAt - now)` (for `retrying`) or `0` (for `queued`).

---

## 3. Force-Stop & Startup Recovery

**Force-Stop does NOT reliably purge WorkManager's internal SQLite database (`androidx.work.workdb`).** Force-Stop kills the process and cancels OS `JobScheduler` jobs, while WorkManager's `ForceStopRunnable` runs on next app launch to reconcile `workdb`. Startup recovery must therefore handle all five cases:

1. **WorkRequest present and pending (`ENQUEUED` / `BLOCKED`):** WorkManager (or `ForceStopRunnable`) will execute it. Do **not** enqueue; `KEEP` also ignores it safely.
2. **WorkRequest `RUNNING` in `workdb`:**
   - If `ActiveWorkerRegistry.isLiveForJob(jobId) == true` (same process): genuinely running -> **leave untouched**.
   - If `ActiveWorkerRegistry.isLiveForJob(jobId) == false`: stale `RUNNING` record from a dead process (or `ForceStopRunnable` hasn't finished resetting it). Isar `recoverInterruptedJobs` resets stale `downloading -> queued` (`oldBootId != newBootId`), and recovery **must not** call `APPEND_OR_REPLACE` behind it; if WorkManager still doesn't schedule it after `ForceStopRunnable`, `KEEP` will enqueue once `workdb` reflects a finished state (or `ForceStopRunnable` resets it to `ENQUEUED` and runs it).
3. **WorkRequest terminal (`SUCCEEDED`, `FAILED`, `CANCELLED`):** For `queued` or `retrying` Isar jobs, `ExistingWorkPolicy.KEEP` replaces finished chains (`isFinished == true`) with a fresh `WorkRequest`.
4. **WorkRequest genuinely missing (empty `WorkInfo` list):** `ExistingWorkPolicy.KEEP` enqueues a fresh `WorkRequest`.
5. **WorkManager DB unavailable (query/enqueue throws):** Isar recovery still commits deterministically; mark `workManagerSyncPending = true` in memory and retry `ensureEnqueued` on next `AppLifecycleState.resumed` or download action.

---

## 4. Kotlin Failure Recovery

When `FlacDownloadWorker.doWork()` throws an unhandled Kotlin exception:
- `finally` destroys `FlutterEngine`, removes `W1` from `ActiveWorkerRegistry`, and releases `jobMutex(jobId)`.
- WorkManager marks `W1` as **`FAILED`** (terminal).
- **`APPEND_OR_REPLACE` vs. `KEEP` vs. Wait:**
  - **`APPEND_OR_REPLACE` is permitted** when `W1` itself schedules a Stage 5C `retrying` successor `W2` before returning `Result.success()`, OR when recovery explicitly replaces a known terminal `FAILED`/`CANCELLED` chain.
  - **`KEEP` is sufficient** for all startup/UI recovery enqueues of `queued`/`retrying` jobs: `KEEP` leaves unfinished (`ENQUEUED`/`RUNNING`/`BLOCKED`) chains untouched and replaces finished (`SUCCEEDED`/`FAILED`/`CANCELLED`) chains.
  - **Recovery must wait (skip)** whenever `ActiveWorkerRegistry.isLiveForJob(jobId) == true` (including `isStopping == true`) OR when `WorkInfo` is `ENQUEUED`/`BLOCKED` (WorkManager will execute it automatically — never append behind a pending auto-rescheduled request).

---

## 5. Ownership & Partial-File Protection

| Operation | Required Preconditions (All Must Hold) | Stale `(workerId, epoch)` Protection |
| :--- | :--- | :--- |
| **Write bytes to `.partial`** | Holds `jobMutex(jobId)`, in `ActiveWorkerRegistry`, committed Isar `(activeWorkerId == W1, epoch == E)`, uncancelled `CancellationToken`. | `W2` cannot acquire `jobMutex(jobId)` or claim Isar until `W1` exits; `W1` aborts writes immediately on `CancellationToken` cancel. |
| **Flush / close sink** | Same `W1` inside `try/finally` or `NonCancellable` cleanup, **while still holding `jobMutex(jobId)` and registered in `ActiveWorkerRegistry`**. | Executed before `W2` can ever enter `claimForExecution` or open `.partial`. |
| **Preserve `.partial`** | Transitioning to `retrying`, releasing `downloading -> queued` on constraint/timeout stop, or entering `reconciling_library`. | `transitionState` checks `expectedEpoch` & `expectedWorkerId`. |
| **Delete `.partial`** | `isSafePartialPath(path) == true` AND (`status == cancelled` OR permanent `status == failed` OR `reconciling_library` verified `destinationPath` exists). | Worker whose `(expectedWorkerId, expectedEpoch)` check fails **never** deletes or truncates `.partial`. |
| **Release Isar ownership** | Inside `Isar.writeTxn` verifying `job.epoch == expectedEpoch && job.activeWorkerId == W1` (after sink is closed). | Mismatch returns `false` and mutates zero fields. |
| **Remove from `ActiveWorkerRegistry`** | Only in `doWork()` `finally` **after** stream cancel, sink close, Isar release (or error log), and `FlutterEngine.destroy()`, right before `jobMutex(jobId).unlock()`. | Guarantees `isLive` remains `true` throughout cleanup. |

---

## 6. Updated Lifecycle & Failure Matrix

| Scenario | WorkManager State | Isar State | Owner (`workerId` / `bootId` / `Mutex`) | Epoch | Scheduler | `.partial` Behavior |
| :--- | :--- | :--- | :--- | :--- | :--- | :--- |
| **Constraint loss during transfer** | `W1`: `RUNNING -> ENQUEUED` (`STOP_REASON_CONSTRAINT_CONNECTIVITY`) | `downloading -> queued` (under `NonCancellable`) | Cleared (`null`), `W1` unlocks `Mutex` after close | `epoch++` | **WorkManager** (auto) | Flushed/closed; preserved for Stage 5B |
| **10-min execution timeout** | `W1`: `RUNNING -> ENQUEUED` (`STOP_REASON_TIMEOUT`) | `downloading -> queued` (under `NonCancellable`) | Cleared (`null`), `W1` unlocks `Mutex` after close | `epoch++` | **WorkManager** (auto) | Flushed/closed; preserved for Stage 5B |
| **User cancellation during transfer** | `cancelUniqueWork` -> `CANCELLED` | `cancelJob`: `* -> cancelled` | Cleared (`null`), `W1` aborts & unlocks `Mutex` | `cancelJob` `epoch++` | **Nobody** | Deleted via `isSafePartialPath` |
| **Process death during transfer** | `W1` reset to `ENQUEUED` on wake | Stale `downloading` (`oldBootId`) | `oldBootId != newBootId` -> recovered | `epoch++` on recovery | **WorkManager** | Preserved at last flush; byte-reconciled |
| **Process death during finalization** | `W1` reset or finished | `reconciling_library` (Stage 5A.2) | `claimForExecution` skips `reconciling_library` | `epoch++` on finish | None | Pre-rename: verified & renamed. Post-rename: `.flac` kept |
| **Transient provider failure** | `W1` `SUCCEEDED`; `W2` `BLOCKED -> ENQUEUED` | `downloading -> retrying` (`nextRetryAt`, `null` owner) | Cleared (`null`) in atomic txn before `W2` enqueue | `epoch++` | **`W1` pre-return** (`APPEND_OR_REPLACE`) | Preserved for Stage 5B |
| **Kotlin exception** | `W1`: `FAILED` | `downloading` (stale `W1`) -> recovered `queued` | `W1` unregistered in `finally`, `Mutex` unlocked | `epoch++` on recovery | **UI Recovery** (`KEEP`) | Preserved; reconciled on recovery |
| **Retry enqueue failure** | No `W2` in `workdb`; `W1` returns `Result.failure()` (`FAILED`) | `retrying` (`nextRetryAt`, `null` owner) | Cleared (`null`) | Already `epoch++` | **Startup Recovery** (`KEEP`) | Preserved |
| **Process death between enqueue & `Result.success()`** | `W1` -> `ENQUEUED`, `W2` -> `BLOCKED` | `retrying` (`nextRetryAt`, `null` owner) | `null`; `W1` checks `nextRetryAt` on wake | Unchanged until claim | **WorkManager** (`W1` -> `W2`) | Preserved; `W1` yields if `now < nextRetryAt` |
| **Force-Stop & manual relaunch** | `ForceStopRunnable` reconciles `workdb` | `recoverInterruptedJobs`: stale `downloading -> queued` | `oldBootId != newBootId` -> cleared | `epoch++` | **Startup Recovery** (`KEEP`) | Preserved; byte-reconciled |
| **WorkManager DB unavailable** | Query/enqueue fails | Isar recovers deterministically | Isar + `ActiveWorkerRegistry` | Normal `epoch++` | Retried on app resume | Preserved & reconciled |
| **UI startup during worker cleanup** | `W1` unwinding `onStopped()` | UI `recoverInterruptedJobs` **skips** `job` | `ActiveWorkerRegistry.isLiveForJob(jobId) == true` | Unchanged by UI | WorkManager / `W1` | `W1` closes sink under `Mutex` |
| **Two workers attempt same job** | Serialized by `"flac:$jobId"` (or competing `W1`/`W2`) | One `claimForExecution` wins `Isar.writeTxn`; loser gets `null` | `W2` waits on `jobMutex(jobId)` & checks `isLive` | Winner `epoch++` | Existing unique chain | Single-writer guaranteed |

---

## 7. Official AndroidX WorkManager 2.10.0 Documentation Verification

| Topic | Official Documentation URL | Documented Guarantee vs. Instrumented Test Assumption |
| :--- | :--- | :--- |
| **`CoroutineWorker`** | https://developer.android.com/reference/kotlin/androidx/work/CoroutineWorker | **Documented:** `startWork()` launches `doWork()` coroutine and cancels its `Job` when stopped; uncaught non-cancellation exceptions map to `Result.failure()`. |
| **`ListenableWorker.onStopped()`** | https://developer.android.com/reference/androidx/work/ListenableWorker#onStopped() | **Documented:** Invoked when WorkManager stops the worker; any `Result` returned after stop is ignored. **Requires instrumented test:** exact timing overlap between `ListenableFuture` cancellation and `NonCancellable` cleanup before a successor starts. |
| **Constraints & Rescheduling** | https://developer.android.com/develop/background-work/background-tasks/persistent/getting-started/define-work | **Documented:** Unmet constraints during execution stop the worker and return the same `WorkRequest` to `ENQUEUED` (not `CANCELLED`). |
| **Unique Work & `KEEP`** | https://developer.android.com/reference/androidx/work/ExistingWorkPolicy | **Documented:** `KEEP` keeps existing unfinished work (`ENQUEUED`, `RUNNING`, `BLOCKED`) and replaces finished work (`SUCCEEDED`, `FAILED`, `CANCELLED`). |
| **`APPEND_OR_REPLACE`** | https://developer.android.com/reference/androidx/work/ExistingWorkPolicy#APPEND_OR_REPLACE | **Documented:** Appends to unfinished chains and starts a fresh chain when existing work is `FAILED` or `CANCELLED`. |
| **`WorkInfo.State` & Stop Reasons** | https://developer.android.com/reference/androidx/work/WorkInfo | **Documented:** `WorkInfo.stopReason` (2.9.0+) reports `STOP_REASON_TIMEOUT`, `STOP_REASON_CONSTRAINT_CONNECTIVITY`, `STOP_REASON_CANCELLED_BY_APP`, etc. |
| **Execution Limits** | https://developer.android.com/develop/background-work/background-tasks/persistent/how-to/long-running | **Documented:** Standard workers are limited to ~10 minutes unless promoted with `setForeground()`. **Requires instrumented test:** verifying `STOP_REASON_TIMEOUT` transition to `ENQUEUED` and `NonCancellable` sink close within OS stop grace window. |

---

## 8. Final Recommendation

1. **Final Ownership Protocol:**
   - **Persisted Isar Lease (`activeWorkerId`, `activeProcessBootId`, `claimedAt`) + `epoch` CAS + In-Process `ActiveWorkerRegistry` (`isLive`, `isStopping`, per-`jobId` `Mutex`)**.
   - `W2` must acquire `jobMutex(jobId)` before engine boot/claim, ensuring `W1` has closed its HTTP stream, flushed/closed `.partial`, released Isar, and destroyed its `FlutterEngine` before `W2` can touch `.partial`.
2. **Final Retry & Recovery Protocol:**
   - **WorkManager** is sole rescheduler for OS/constraint/timeout/crash interruptions (zero manual enqueue in `onStopped()`).
   - **App Code** uses atomic `retrying` + ownership release -> `APPEND_OR_REPLACE` pre-return enqueue for Stage 5C retries, and `KEEP` in startup recovery for missing/terminal chains (including Force-Stop and enqueue-failure recovery).
   - Disable Dart `_retryTimers` on Android (`!Platform.isAndroid`).
3. **Schema Changes (`DownloadJob` in `lib/features/library/domain/models/models.dart`):**
   - `String? activeWorkerId;`
   - `String? activeProcessBootId;`
   - `DateTime? claimedAt;`
4. **Required Windows Concurrency Tests:**
   - Same-process stopped-worker recovery (`isLive == false`) vs live-worker protection (`isLive == true`).
   - Stale `W1` rejection (`expectedEpoch`, `expectedWorkerId`) after `W2` takeover.
   - Cross-isolate `recoverInterruptedJobs()` vs `claimForExecution()` and `cancelJob()` vs `claimForExecution()`.
   - Duplicate `claimForExecution` rejection and `retrying` early-wake guard (`now < nextRetryAt`).
5. **Required Android Instrumented & On-Device Tests:**
   - Overlapping replacement `doWork()` while `W1` is in `NonCancellable` cleanup (verifying `jobMutex(jobId)` prevents concurrent `.partial` writes).
   - `onStopped()` (`STOP_REASON_CONSTRAINT_CONNECTIVITY`, `STOP_REASON_TIMEOUT`, `STOP_REASON_CANCELLED_BY_APP`) verifying `ENQUEUED` vs `CANCELLED` without duplicate enqueues.
   - `APPEND_OR_REPLACE` retry handoff + simulated crash between enqueue and `Result.success()`.
   - `adb shell am kill` during transfer & `reconciling_library`, plus Force-Stop + manual relaunch.
6. **Explicit Stage 5D.2b Acceptance Criteria:**
   - All Windows Isar concurrency, stale-worker, and Stage 5A.2/5B.1/5C.1 regression tests pass.
   - All Android instrumented/on-device tests pass on real Android hardware/emulator (JDK 17 + Android SDK `platforms;android-37` + `ndk;28.2.13676358` + `adb`) with zero concurrent `.partial` writers, zero lost retries, zero stuck `downloading` jobs, zero resurrected `cancelled` jobs, and verified `.flac` playback.
