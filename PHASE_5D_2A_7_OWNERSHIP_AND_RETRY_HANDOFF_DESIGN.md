# PHASE 5D.2A.7 — CANCELLATION OWNERSHIP & DURABLE RETRY HANDOFF DESIGN

**Repository:** `C:\Users\advai\.gemini\antigravity\scratch\Music-Research\Looper`  
**Milestone:** 5D.2a.7 (Design Only — No Source Code, Schema, Gradle, Manifest, or Test Edits)  
**WorkManager Version:** `androidx.work:work-runtime-ktx:2.10.0` (`android/app/build.gradle.kts`)  
**Inputs:** `PHASE_5D_2A_6_CANCELLATION_EXECUTOR_ISOLATION_AUDIT.md`, `PHASE_5D_2A_5_HANDOFF_CRASH_CONSISTENCY_AUDIT.md`

---

## 1. Separating Cancellation Request from Ownership Release

### Protocol Rules
Stage 5D.2a.6 cleared `activeWorkerId`, `activeProcessBootId`, and `claimedAt` inside `cancelJob()`, creating a window where UI or another worker could delete or overwrite `.partial` while `W1` still held an open `IOSink`. Stage 5D.2a.7 **separates cancellation intent from ownership release**:

1. **Cancellation Request (`cancelJob(jobId)` in `Isar.writeTxn`):**
   - If `status in {completed, reconciling_library}`: no-op; returns current `epoch`.
   - Otherwise: sets `status = cancelled`, `nextRetryAt = null`, `workManagerEnqueuePending = false`, increments `epoch++`, and **retains `activeWorkerId`, `activeProcessBootId`, `claimedAt` if `activeWorkerId != null`**.
   - Calls `WorkManager.cancelUniqueWork("flac:$jobId")`.
   - If `activeWorkerId == null` (job was unowned: `queued`, `retrying`, `failed`), UI/recovery may delete `.partial` immediately after confirming `ActiveWorkerRegistry.isLiveForJob(jobId) == false`.
2. **Active Worker Shutdown (`W1`):**
   - `W1` detects cancellation (`CancellationToken` via `onStopped()`, or Isar `status == cancelled` / `epoch != expectedEpoch`), stops reading/writing bytes, aborts the HTTP stream, and closes `IOSink` (`await sink.close()`).
   - **Authorized Cancellation Finalization (`finalizeCancellationCleanup(jobId, workerId: W1)` in `Isar.writeTxn`):**
     - Requires `job.status == cancelled` AND `job.activeWorkerId == W1` AND `job.activeProcessBootId == currentProcessBootId`. *(Uses `activeWorkerId == W1` rather than `expectedEpoch == E` because `cancelJob` intentionally bumped `epoch` to `E + 1`.)*
     - Deletes `.partial` (`isSafePartialPath`) **only** after `sink.close()` succeeded and while `W1` holds `jobMutex(jobId)`.
     - Clears `activeWorkerId = null`, `activeProcessBootId = null`, `claimedAt = null`, `partialPath = null`, `downloadedBytes = 0`, and increments `epoch++` (`E + 2`).
   - Only **after** `finalizeCancellationCleanup` commits and `FlutterEngine.destroy()` finishes does `W1` exit `ActiveWorkerRegistry` and unlock `jobMutex(jobId)`.
3. **Stale Worker & Re-Enqueue Protection:**
   - Any stale worker `W0` with `activeWorkerId != W0` fails `finalizeCancellationCleanup` and `transitionState` atomically.
   - Re-enqueuing the same `jobId` while `status == cancelled` and `activeWorkerId != null` (with live `ActiveWorkerRegistry.isLive(activeWorkerId)`) is rejected/deferred until `W1` releases ownership.
4. **Process Death Before Cleanup:**
   - On next process start, `job.activeProcessBootId != currentProcessBootId` proves `W1`'s OS process died and the kernel closed its file descriptors; `recoverInterruptedJobs()` safely deletes `.partial` (`isSafePartialPath`), clears ownership (`null`), and bumps `epoch++`.

---

## 2. State-Transition Table

| From State | Event / Actor | Guard (Inside `Isar.writeTxn`) | To State | Ownership Fields | `epoch` |
| :--- | :--- | :--- | :--- | :--- | :--- |
| `queued` / due `retrying` | `claimForExecution(W1)` | `isWorkerLiveForJob == false` (or `activeWorkerId == null`) | `downloading` | Set `W1`, `currentBootId`, `claimedAt` | `+1` |
| Stale `downloading` / `verifying` | `claimForExecution(W2)` | `oldBootId != currentBootId` OR `!isLive(oldWorker)` | `downloading` | Set `W2`, `currentBootId`, `claimedAt` | `+1` |
| `downloading` | `transitionState(verifying)` | `expectedEpoch == E && activeWorkerId == W1` | `verifying` | Retained (`W1`) | `+1` |
| `verifying` | `transitionState(reconciling_library)` | `expectedEpoch == E && activeWorkerId == W1` | `reconciling_library` | Cleared (`null`) | `+1` |
| `reconciling_library` | Stage 5A.2 finalization | `expectedEpoch == E` | `completed` | `null` | `+1` |
| `downloading` / `verifying` | Transient failure (`W1`) | `expectedEpoch == E && activeWorkerId == W1` | `retrying` (`nextRetryAt`, `workManagerEnqueuePending = true`) | Cleared (`null`) | `+1` |
| `downloading` / `verifying` | `onStopped()` release (`W1`) | `expectedEpoch == E && activeWorkerId == W1 && status != cancelled` | `queued` (reconciled `downloadedBytes`) | Cleared (`null`) | `+1` |
| `queued` / `retrying` / `failed` | `cancelJob()` | `activeWorkerId == null` | `cancelled` (`workManagerEnqueuePending = false`) | Remains `null` | `+1` |
| `downloading` / `verifying` | `cancelJob()` | `activeWorkerId != null` | `cancelled` (`workManagerEnqueuePending = false`) | **Retained (`W1`, `bootId`)** | `+1` |
| `cancelled` (retained `W1`) | `W1` `finalizeCancellationCleanup` | `status == cancelled && activeWorkerId == W1 && bootId == currentBootId` | `cancelled` (`.partial` deleted) | Cleared (`null`) | `+1` |
| `cancelled` (dead process) | `recoverInterruptedJobs` | `status == cancelled && activeWorkerId != null && bootId != currentBootId` | `cancelled` (`.partial` deleted) | Cleared (`null`) | `+1` |

---

## 3. File-Ownership & Authorization Table

| Operation | Authorized Actor | Required Ownership & Lock State | Prohibited Actors |
| :--- | :--- | :--- | :--- |
| **Open / write `.partial`** | Active `W1` | Holds `jobMutex(jobId)` + `isLive(W1)` + Isar `(activeWorkerId == W1, epoch == E, status == downloading)` + uncancelled `CancellationToken`. | UI, recovery, stale `W0`, or waiting `W2`. |
| **Flush / close `IOSink`** | Active `W1` | Same `W1` inside `try/finally` or `NonCancellable` cleanup, before unlocking `jobMutex(jobId)`. | Any other isolate/worker. |
| **Delete `.partial` (on cancel)** | Owner `W1` (live) OR Recovery (dead owner) | `W1`: sink closed + `finalizeCancellationCleanup` (`activeWorkerId == W1, status == cancelled`). Recovery: `status == cancelled` AND (`activeWorkerId == null` OR `oldBootId != currentBootId` OR `!isLive(activeWorkerId)`). | UI `cancelJob()` while `isLive(W1) == true`. |
| **Verify & rename `.partial -> .flac`** | Active `W1` (or Stage 5A.2 recovery) | `W1`: holds `jobMutex(jobId)` + `(W1, E)`. Recovery: `status == reconciling_library` (never claimed by workers). | Cancelled/stale workers. |

---

## 4. Cancellation Lifecycle Matrix

| Stage | `cancelJob()` Action | `W1` Action | `.partial` Disposition | `epoch` / Ownership |
| :--- | :--- | :--- | :--- | :--- |
| **Before `claimForExecution`** | `status = cancelled`, `epoch++`, `cancelUniqueWork` | `claimForExecution` sees `cancelled`, returns `null` | Deleted by recovery if `activeWorkerId == null` | Ownership stays `null` |
| **During connection / metadata** | `status = cancelled`, `epoch++`, `cancelUniqueWork` | `CancellationToken` aborts HTTP; no sink opened; `finalizeCancellationCleanup` | Deleted if pre-existing | Retained during unwind -> cleared by `W1` |
| **During active transfer** | `status = cancelled`, `epoch++`, `cancelUniqueWork` | Stops write loop, aborts HTTP, **closes `IOSink`**, `finalizeCancellationCleanup` | Deleted by `W1` after `sink.close()` | `E -> E+1` (cancel) -> `E+2` (release) |
| **During `verifying`** | `status = cancelled`, `epoch++`, `cancelUniqueWork` | `FlacVerifier` aborts; `finalizeCancellationCleanup` | Deleted by `W1` | `E -> E+1 -> E+2` |
| **During `reconciling_library`** | No-op (returns current `epoch`) | Completes rename & idempotent `Song` insert | Renamed to `.flac` (Stage 5A.2 preserved) | Normal completion `epoch++` |

---

## 5. Durable Retry Enqueue Recovery & Crash-Window Matrix

### Durable Reconciliation Mechanism (Zero In-Memory Engine Flags)
To handle WorkManager enqueue failure while the app stays open in the foreground without relying on in-memory flags or future lifecycle-resume events:
1. **`DownloadJob.workManagerEnqueuePending` (`bool`, persisted in Isar):**
   - Set to `true` inside the **same `Isar.writeTxn`** that commits `queued` or `retrying` (`nextRetryAt = T`).
   - Cleared (`false`) by `markWorkManagerEnqueued(jobId, expectedEpoch)` only after `WorkManager.enqueueUniqueWork(...)` succeeds.
2. **Concrete Triggers (All Scheduler-Only; Never Execute Downloads):**
   - **UI Isolate Isar Watcher (`WorkManagerReconciler`):** Subscribes to Isar's `downloadJobs.filter().workManagerEnqueuePendingEqualTo(true).watch(fireImmediately: true)`. Whenever `W1` (or UI) persists `workManagerEnqueuePending = true` and `W1`'s enqueue fails, Isar immediately notifies the live UI isolate, which calls `WorkManager.enqueueUniqueWork("flac:$jobId", KEEP, initialDelay = max(0, T - now))`.
   - **WorkManager DB Temporarily Unavailable:** If `WorkManagerReconciler`'s `enqueueUniqueWork` also fails while UI remains open, `WorkManagerReconciler` schedules a **scheduler-only** backoff retry timer (purely to retry `WorkManager.enqueueUniqueWork(KEEP)` — never to run Dart downloads) until `markWorkManagerEnqueued` succeeds, and `AppLifecycleState.resumed` / `dbInitializerProvider` also reconcile on startup/resume.
   - **Process Death:** `workManagerEnqueuePending = true` persists in Isar across engine destruction and process death; next app launch reconciles via `dbInitializerProvider`.

### Retry-Enqueue Crash-Window Matrix

| Crash / Failure Window | Isar State | WorkManager State | Recovery Owner & Action |
| :--- | :--- | :--- | :--- |
| **Crash before `retrying` txn** | `downloading` (`oldBootId`, `W1`) | `W1` reset to `ENQUEUED` | Next wake (`oldBootId != newBootId`) recovers `downloading -> queued` (no `retryCount++`). |
| **Isar commits `retrying` + `workManagerEnqueuePending = true`; WorkManager enqueue throws (app stays open)** | `retrying`, `nextRetryAt = T`, `workManagerEnqueuePending = true`, owner `null` | No `W2` | `W1` returns `Result.failure()`. UI Isar `watch()` fires immediately -> `WorkManagerReconciler` enqueues `W2` (`KEEP`, `delay = max(0, T - now)`) -> clears flag. |
| **WorkManager DB unavailable while app open** | `retrying`, `workManagerEnqueuePending = true` | Unavailable | `WorkManagerReconciler` retries `enqueueUniqueWork(KEEP)` with scheduler-only backoff; Isar `nextRetryAt` remains authoritative. |
| **Enqueue succeeds; process dies before `markWorkManagerEnqueued` or `Result.success()`** | `retrying`, `nextRetryAt = T`, `workManagerEnqueuePending = true` | `W1` -> `ENQUEUED`, `W2` -> `BLOCKED` | On wake: `W1` checks `T`; if `now < T` returns `Result.success()` (unblocks `W2`); if `now >= T` claims & runs (`W2` becomes no-op). `WorkManagerReconciler` sees `ENQUEUED`/`BLOCKED` via `KEEP` and clears `workManagerEnqueuePending = false`. |
| **`nextRetryAt` passes while app closed** | `retrying`, `nextRetryAt = T` | `W2` wakes at `T` (or missing if enqueue failed) | If `W2` exists, WorkManager runs `W2`. If missing, next launch enqueues with `delay = 0` (`KEEP`). |

---

## 6. WorkManager `APPEND_OR_REPLACE` Timing Test Plan

- **Documented Guarantees (`developer.android.com`, WorkManager 2.10.0):**
  - Chained dependents remain `BLOCKED` until predecessor returns `Result.success()`, then move `BLOCKED -> ENQUEUED`.
  - Stopping a `CoroutineWorker` via constraint loss or ~10-min timeout returns the same `WorkRequest` to `ENQUEUED` (not `CANCELLED`).
- **Unresolved Assumptions Requiring Instrumented Tests (`WorkManagerTestInitHelper` / `TestDriver`):**
  1. **Delay anchor:** Measure whether `setInitialDelay(D)` on `W2` (initially `BLOCKED`) counts from `enqueueUniqueWork()` or from `BLOCKED -> ENQUEUED` transition.
  2. **Predecessor interruption:** Stop `W1` (`STOP_REASON_TIMEOUT` / constraint loss) before `Result.success()`; observe `W1` re-execution and `W2` staying `BLOCKED` until `W1` returns `Result.success()`.
  3. **Early wake (`now < nextRetryAt`):** Verify `W1` yields (`Result.success()`) without claiming and `W2` does not start before `nextRetryAt`.
  4. **Overdue wake (`now >= nextRetryAt`):** Verify `W1` claims (`retryCount++`) and `W2` exits as a no-op.
  5. **No stranded / premature retries:** Assert every `retrying` job executes at or after `nextRetryAt` and never drops.

---

## 7. Cleanup, Mutex & Worker Lifecycle Safety Boundaries

- **`onStopped()` stays lightweight:** Only sets `handle.isStopping = true` and trips `CancellationToken` (O(1) in-memory, zero I/O or Isar calls). All async cleanup runs in `doWork()`'s `finally { withContext(NonCancellable) { ... } }`.
- **10-minute execution limit:** Standard workers hit `STOP_REASON_TIMEOUT` at ~10 min and auto-reschedule as `ENQUEUED`; `W1` closes `IOSink` cleanly under `NonCancellable`, releases `downloading -> queued`, and resumes via Stage 5B `Range` on next wake.
- **Safety boundaries:**
  - **HTTP stream hang:** Separate `sink.close()` from socket teardown; once `sink.close()` succeeds, `W1` cannot write bytes. If `sink.close()` hangs/fails, `jobMutex(jobId)` **stays locked** and `ActiveWorkerRegistry.isLiveForJob(jobId)` stays `true` — **a timeout NEVER transfers file ownership**.
  - **Isar release failure / `FlutterEngine.destroy()` failure:** Only if `sink.close()` **already succeeded**, `W1` logs the error, unregisters from `ActiveWorkerRegistry`, and unlocks `jobMutex(jobId)` (leaving stale Isar `W1` for safe reclaim since `isLive(W1) == false`).
  - **Cross-process proof:** `processBootId` is an in-memory UUID from `LooperApplication.onCreate()`; since `com.looper.music` runs in a single OS process, `activeProcessBootId != currentProcessBootId` proves the kernel already terminated the old process and closed all its file descriptors.

---

## 8. Explicit Invariants, Acceptance Criteria & Unresolved Risks

### Schema Changes (`DownloadJob` in `lib/features/library/domain/models/models.dart`)
- `String? activeWorkerId;`
- `String? activeProcessBootId;`
- `DateTime? claimedAt;`
- `bool workManagerEnqueuePending = false;`

### Explicit Acceptance Criteria for Stage 5D.2b
- Stage 5A.2, 5B.1, 5C.1, and Desktop behavior remain 100% intact.
- Windows concurrency tests pass for retained-ownership `cancelJob` + `finalizeCancellationCleanup`, `workManagerEnqueuePending` reconciliation, stale `(workerId, epoch)` rejection, and cross-isolate claims.
- Android instrumented/on-device tests (JDK 17 + Android SDK `platforms;android-37` + `ndk;28.2.13676358` + `adb`) pass all Section 6 timing tests, `jobMutex` overlap tests, `adb shell am kill`, and Force-Stop + relaunch tests.

### Unresolved Risks & Evidence Needed to Close
1. **`setInitialDelay` clock origin on `BLOCKED` successors in WorkManager 2.10.0** -> Close via Section 6 instrumented test.
2. **OS stop grace window vs. `NonCancellable` `sink.close()` duration under `STOP_REASON_TIMEOUT`** -> Close via instrumented timeout/preemption test measuring teardown latency.
3. **Android build/emulator environment availability** -> Currently missing JDK 17, Android SDK, and device/emulator on this host; required before Stage 5D.2b on-device validation.

**Stopped for review. No source code, schema, Gradle, manifest, or test files were modified.**
