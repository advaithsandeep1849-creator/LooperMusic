# PHASE 5D.2A.3 — WORKER LIVENESS, OWNERSHIP HANDOFF & STOP SEMANTICS

**Repository:** `C:\Users\advai\.gemini\antigravity\scratch\Music-Research\Looper`  
**Milestone:** 5D.2a.3 (Design Only — No Source, Schema, Gradle, Manifest, or Test Edits)  
**Inputs:** `PHASE_5D_1_1_ARCHITECTURE_CORRECTION.md`, `PHASE_5D_2A_IMPLEMENTATION_REPORT.md`, `PHASE_5D_2A_1_ANDROID_VALIDATION_REPORT.md`, `PHASE_5D_2A_2_OWNERSHIP_RECOVERY_DESIGN.md`

---

## 1. Resolving the Process Identity Flaw

### Why `activeProcessBootId == currentProcessBootId` Is Insufficient
In `PHASE_5D_2A_2_OWNERSHIP_RECOVERY_DESIGN.md`, `activeProcessBootId == currentProcessBootId` was used as proof that the worker owning a `DownloadJob` is still alive. That assumption is **false** whenever a WorkManager worker stops, is preempted, or fails **without killing the Android OS process** (for example, while `MainActivity` is open or cached in the background):

- `FlacDownloadWorker` and `MainActivity` share the `com.looper.music` OS process, so `currentProcessBootId` remains unchanged across worker lifecycles.
- WorkManager can stop `W1` (10-minute execution limit, constraint loss, user cancellation) or `W1` can throw an unhandled exception while `currentProcessBootId` stays identical.
- Therefore, `activeProcessBootId == currentProcessBootId` proves **only** that the OS process has not restarted; it **cannot** prove that worker `W1` is still executing.

### Two-Layer Ownership & Liveness Protocol
To distinguish all five required states reliably without arbitrary timeouts, ownership combines **persisted Isar lease identity** with an **in-process live worker registry**:

1. **Persisted Ownership Lease (Isar `DownloadJob`):**
   - `activeWorkerId` (`String?`): The unique `WorkRequest` UUID (`WorkerParameters.id.toString()`) of the worker holding the claim.
   - `activeProcessBootId` (`String?`): The in-memory UUID generated once per OS process in `LooperApplication.onCreate()`.
   - `claimedAt` (`DateTime?`): Diagnostic timestamp of when the lease was granted (never used as an expiry timeout).
2. **In-Process Live Worker Registry (`ActiveWorkerRegistry` in Kotlin `LooperApplication`):**
   - A thread-safe `ConcurrentHashMap<String, ActiveWorkerHandle>` keyed by `workerId`, storing `{ workerId, jobId, isStopping }`.
   - **Registration:** `FlacDownloadWorker.doWork()` registers `workerId` **before** invoking Dart `claimForExecution`, and marks `isStopping = true` in `onStopped()`.
   - **Unregistration:** `doWork()` removes `workerId` inside `withContext(NonCancellable)` in its `finally` block (guaranteed on normal return, exception, or coroutine cancellation while the process is alive).
   - Exposed to Dart (UI startup recovery and background worker isolate) via a lightweight synchronous/MethodChannel or FFI/callback query `isWorkerLive(workerId) -> bool`.

### Exact State Discrimination Table

| Condition | Meaning |
| :--- | :--- |
| `status in {downloading, verifying}` AND `activeProcessBootId == currentProcessBootId` AND `ActiveWorkerRegistry.isLive(activeWorkerId) == true` (with `isStopping == false`) | **1. Live worker (`W1`):** `W1.doWork()` is actively executing in this OS process. Never reset or reclaim. |
| `status in {downloading, verifying}` AND `activeProcessBootId == currentProcessBootId` AND `ActiveWorkerRegistry.isLive(activeWorkerId) == false` | **2. Worker stopped while process remains alive** (or **5. Stale ownership record left by interrupted cleanup**): `W1` has already exited `doWork()` in this process without clearing Isar. Safe to recover/reclaim immediately. |
| `status in {downloading, verifying}` AND (`activeProcessBootId == null` OR `activeProcessBootId != currentProcessBootId`) | **3. Worker whose process has died:** The OS process that created `activeProcessBootId` no longer exists. Safe to recover/reclaim immediately. |
| WorkManager `WorkRequest` `W2` is `ENQUEUED` or `BLOCKED` AND `W2 != job.activeWorkerId` | **4. Successor WorkRequest waiting to execute:** `W2` has not entered `claimForExecution` yet and owns neither Isar nor the `.partial` file. |
| `status in {downloading, verifying}` AND `activeProcessBootId == currentProcessBootId` AND `ActiveWorkerRegistry.isLive(activeWorkerId) == true` AND `isStopping == true` | **Unwinding worker:** `W1` received `onStopped()` and is currently flushing/closing its HTTP stream and releasing Isar in `finally`. `W2` waits (WorkManager serializes unique work) and UI recovery does not clobber `.partial` mid-close. |

---

## 2. Safe Ownership Handoff (`W1` -> `W2`)

### Serialization & Distinct Identity
- **Unique-Work Serialization:** All WorkRequests for a job use unique work name `"flac:$jobId"`.
- **`APPEND_OR_REPLACE` Successor Execution:** When `W1` schedules a retry or continuation, it enqueues `W2` with `ExistingWorkPolicy.APPEND_OR_REPLACE`. WorkManager assigns `W2` a **distinct `WorkRequest` UUID (`W2 != W1`)** and holds `W2` in `BLOCKED` until `W1.doWork()` terminates (returns `Result` or finishes cancellation).
- **Atomic Handoff Inside `Isar.writeTxn`:**
  1. `W2` registers `W2` in `ActiveWorkerRegistry` upon entering `doWork()`.
  2. `W2` calls `claimForExecution(jobId, workerId: W2, processBootId: currentProcessBootId, isWorkerLive: registryCheck)`:
     - If `job.status` is `cancelled`, `completed`, or `reconciling_library`: **returns `null`** (never resurrects or hijacks finalization).
     - If `job.status` is `queued` or due `retrying`: transitions to `downloading`, sets `activeWorkerId = W2`, `activeProcessBootId = currentProcessBootId`, `claimedAt = now`, `nextRetryAt = null`, increments `epoch++` (and `retryCount++` **only** if `wasRetrying`).
     - If `job.status` is `downloading` or `verifying`:
       - Checks `ownerAlive = (job.activeProcessBootId == currentProcessBootId) && (job.activeWorkerId != null) && (job.activeWorkerId != W2) && isWorkerLive(job.activeWorkerId)`.
       - If `ownerAlive == true`: **returns `null`** (rejects duplicate/concurrent execution).
       - If `ownerAlive == false`: `W1` is provably dead/exited. In the **same** `Isar.writeTxn`, `claimForExecution` reconciles `downloadedBytes = _reconcilePartialBytes(job.partialPath)`, sets `status = downloading`, `activeWorkerId = W2`, `activeProcessBootId = currentProcessBootId`, `claimedAt = now`, `nextRetryAt = null`, and increments `epoch++` (without incrementing `retryCount`).
- **Stale-Worker Rejection & Single-Writer Partial File Guarantee:**
  - Every `transitionState(...)` call from a worker requires **both** `expectedEpoch` and `expectedWorkerId`.
  - Before `W2` opens `.partial` for writing, `W2` must hold the committed Isar claim (`activeWorkerId == W2`).
  - If `W1` had any delayed callback after losing ownership, `W1`'s `expectedEpoch` and `expectedWorkerId` checks fail in Isar, and `W1`'s `CancellationToken` has already aborted its stream/sink before `W1` exited `ActiveWorkerRegistry`. Thus two workers never write to the same `.partial` file concurrently.

---

## 3. Worker Stop Semantics

### Critical Distinction: `onStopped()` vs. `doWork()`
- **`onStopped()`** is an asynchronous signal from WorkManager notifying the worker that its `WorkRequest` is being stopped (cancellation, constraint loss, 10-minute timeout, or OS preemption). It **returns `Unit`**, cannot return a WorkManager `Result`, and executes alongside WorkManager cancelling `doWork()`'s coroutine `Job`.
- **`doWork()`** is the suspending `CoroutineWorker` entry point that normally returns `Result.success()` / `Result.failure()`. Once WorkManager cancels `doWork()`, WorkManager transitions that `WorkRequest` to `CANCELLED` **even if `doWork()` catches `CancellationException`**.
- **Process termination (`SIGKILL` / OOM / `Force-Stop`)** kills the process immediately: neither `onStopped()`, `doWork()`'s `finally`, nor Dart cleanup runs. **Cleanup is never assumed after process termination.**

### Exact Lifecycle by Termination Cause

| Termination Cause | `onStopped()` Called? | `doWork()` Return / Exit | Dart & File Cleanup | Isar State & Next Scheduling |
| :--- | :--- | :--- | :--- | :--- |
| **1. Normal completion** | No | Returns `Result.success()` after `finally` unregisters `W1` and destroys `FlutterEngine`. | Stage 5A.2 write-ahead `reconciling_library` -> rename `.partial` to `.flac` -> idempotent `Song` insert. | `status = completed`, `activeWorkerId = null`, `activeProcessBootId = null`, `epoch++`. |
| **2. User cancellation** | Yes (via `cancelUniqueWork("flac:$jobId")`) | Unwinds via `CancellationException`, unregisters `W1` in `finally`, destroys `FlutterEngine`. | `CancellationToken` closes HTTP stream/sink; `.partial` deleted via `isSafePartialPath` (never touches `Song` or `completed`/`reconciling_library`). | `cancelJob` sets `status = cancelled`, clears ownership & `nextRetryAt`, `epoch++`. Never resurrected. |
| **3. Network constraint interruption** | Yes (`NetworkType.CONNECTED` lost) | WorkManager marks `W1` `CANCELLED`. `doWork()` unwinds, unregisters `W1`, destroys `FlutterEngine`. | `CancellationToken` flushes & closes `.partial` sink cleanly, preserving downloaded bytes on disk. | Under `NonCancellable`, if not `cancelled`/`reconciling_library`/`completed`, Dart releases `downloading -> queued`, reconciles `downloadedBytes`, clears ownership, `epoch++`; Kotlin re-enqueues fresh `WorkRequest` (`KEEP`, `NetworkType.CONNECTED`). |
| **4. WorkManager stops worker (10-min limit / OS preemption)** | Yes (`isStopping = true`) | WorkManager marks `W1` `CANCELLED`. `doWork()` awaits bounded Dart sink close under `NonCancellable`, unregisters `W1`, destroys `FlutterEngine`. | `.partial` flushed/closed and preserved on disk for Stage 5B `Range` resume. | Under `NonCancellable`, Dart releases `downloading -> queued` (or preserves `retrying`), clears ownership, `epoch++`; Kotlin enqueues fresh `WorkRequest` (`APPEND_OR_REPLACE`, `delay=0`). |
| **5. Worker exception (process stays alive)** | No | Dart error -> `Result.success()` (if handled as `retrying`/`failed`). Unhandled Kotlin error -> `Result.failure()`. `finally` unregisters `W1` & destroys `FlutterEngine`. | Stream/sink closed in Dart `try/finally`. `.partial` preserved for `retrying`, deleted on permanent `failed`. | Transient -> `retrying` + `nextRetryAt` + `APPEND_OR_REPLACE` `W2`. Permanent -> `failed`. Unhandled Kotlin crash -> `W1` removed from `ActiveWorkerRegistry`, allowing immediate same-process recovery. |
| **6. Process termination during transfer** | **No** | Process killed immediately; no `finally`. | `.partial` remains on disk at last flushed offset. | Isar remains `downloading` with `activeProcessBootId = oldBootId`. Next wake (`oldBootId != currentProcessBootId`) recovers & resumes from actual `.partial` length. |
| **7. Process termination during finalization** | **No** | Process killed immediately; no `finally`. | Either `.partial` exists (pre-rename) or `.flac` exists at `destinationPath` (post-rename). | Isar remains `reconciling_library`. Stage 5A.2 `recoverInterruptedJobs` completes/reconciles idempotently without redownloading. |

---

## 4. Reassessing `WorkInfo` States

Recovery and scheduling **must not** conflate WorkManager's `WorkInfo` with Isar's `DownloadJob.status` or worker liveness:

1. **Individual `WorkRequest` state:** Lifecycle of a single `UUID` attempt (`W1` or `W2`).
2. **Unique-work chain state (`"flac:$jobId"`):** List of `WorkInfo` items in the chain (e.g., `[W1 (RUNNING), W2 (BLOCKED)]`).
3. **Isar `DownloadJob` state:** Authoritative domain state (`queued`, `downloading`, `verifying`, `reconciling_library`, `retrying`, `completed`, `failed`, `cancelled`).
4. **Ownership state:** `(activeWorkerId, activeProcessBootId)` + `ActiveWorkerRegistry` liveness.

| `WorkInfo.State` | Individual Request Meaning | Unique-Work Chain Meaning | Effect on Recovery & Ownership |
| :--- | :--- | :--- | :--- |
| **`ENQUEUED`** | Request is waiting in WorkManager (for `initialDelay`, constraints, or executor slot). | No predecessor is blocking it; it has **not** started `doWork()`. | Does **not** own Isar. If Isar is stale `downloading` from a dead worker/process while `W2` is `ENQUEUED`, `W2` will atomically recover+claim when it runs (or UI can reset stale `downloading -> queued` safely). |
| **`RUNNING`** | `doWork()` is executing right now in the live OS process. | Active head of chain. | Confirm via `ActiveWorkerRegistry.isLive(activeWorkerId)`. **Never** reset or double-enqueue (`KEEP` preserves chain). |
| **`BLOCKED`** | Successor `W2` is waiting behind a predecessor in the unique chain. | **Not proof that a worker is currently running:** the predecessor may be `ENQUEUED` (waiting for network) or just finishing. | Leave chain untouched; do **not** treat `BLOCKED` as proof that `W1` is live in Isar—liveness comes from `ActiveWorkerRegistry` + `activeProcessBootId`. |
| **`SUCCEEDED`** | That specific `WorkRequest` returned `Result.success()`. | Predecessor finished; successor (if any) unblocks. | **Not proof that the download job completed:** `W1` also returns `Result.success()` when scheduling `retrying` (`W2`) or releasing `queued`. Isar `DownloadJob.status` is authoritative. |
| **`FAILED`** | That specific `WorkRequest` returned `Result.failure()` or threw an unhandled exception. | Chain stops (any `BLOCKED` dependent fails/cancels). | Clear stale ownership if `!ActiveWorkerRegistry.isLive(activeWorkerId)`; recover `downloading`/`verifying -> queued` and re-enqueue if Isar is not terminal. |
| **`CANCELLED`** | `WorkRequest` was cancelled by user (`cancelUniqueWork`) OR stopped by WorkManager (`onStopped`). | Chain stops. | If Isar `status == cancelled`, **never resurrect**. If Isar is `downloading`/`queued`/`retrying` (from `onStopped` preemption or constraint stop) and `!ActiveWorkerRegistry.isLive(activeWorkerId)`, recover to `queued` and re-enqueue. |

---

## 5. Recovery Under Concurrency (Scenarios A–J)

| Scenario | Winning Transaction | Ownership Identity (`workerId` / `bootId` / `Registry`) | Epoch Behavior | Partial-File Handling |
| :--- | :--- | :--- | :--- | :--- |
| **A. `MainActivity` starts while `W1` is downloading** | `W1`'s earlier `claimForExecution` already committed. UI `recoverInterruptedJobs` skips `job`. | `activeWorkerId = W1`, `activeProcessBootId = currentBootId`, `Registry.isLive(W1) == true`. | Unchanged by UI; `W1` continues with its `expectedEpoch`. | Exclusively written by `W1`. |
| **B. `W1` stops while `MainActivity` is running** | `W1`'s `NonCancellable` cleanup `transitionState(downloading -> queued)` (or if `W1` couldn't run cleanup, UI `recoverInterruptedJobs` after `W1` leaves `Registry`). | `W1` leaves `Registry`; `activeWorkerId = null`, `activeProcessBootId = null`. | Bumped `epoch++` by whichever transaction transitions `downloading -> queued`. | Flushed & closed by `W1` before leaving `Registry`; preserved on disk with reconciled `downloadedBytes`. |
| **C. `W1` fails without killing the process** | Handled Dart failure: `W1` `transitionState(retrying/failed)`. Unhandled Kotlin crash: `W1` exits `Registry` in `finally`; UI recovery or `W2` wins next `writeTxn`. | Cleared on handled transition, or stale `W1` detected as `!Registry.isLive(W1)` on unhandled crash. | Bumped `epoch++` on handled transition or on recovery/reclaim. | Preserved on `retrying`/crash recovery; deleted on permanent `failed`. |
| **D. `W1` is replaced by `W2` in the same process** | `W1` exits `doWork()` (and `Registry`); WorkManager starts `W2`; `W2`'s `claimForExecution` wins `Isar.writeTxn`. | `W1` removed from `Registry`; `W2` registered in `Registry`; Isar updated `W1 -> W2` (same `currentBootId`). | `W1` release `epoch++` (if clean), then `W2` claim `epoch++`. | `W1` closed sink before exit; `W2` reconciles `.partial` byte length and resumes via Stage 5B `Range`. |
| **E. Android kills the process during transfer** | Next wake (`MainActivity` `recoverInterruptedJobs` or WorkManager `W2` `claimForExecution`) wins `Isar.writeTxn` first. | `oldBootId != newBootId` proves `W1` is dead. Winner sets `null` (UI) or `W2 + newBootId` (worker). | Winner bumps `epoch++`; if UI won (`queued`), `W2` later bumps `epoch++` on claim. | Preserved on disk; `downloadedBytes` reconciled to actual disk size; Stage 5B validates `If-Range` / `206` / `200` / `416`. |
| **F. Android kills the process during finalization** | Stage 5A.2 `recoverInterruptedJobs` (inside `Isar.writeTxn`) reconciles `reconciling_library`. | `claimForExecution` **never** claims `reconciling_library`. | `epoch++` on reconciliation completion (`completed`) or fallback (`queued` if both files missing). | Pre-rename: `.partial` verified & renamed to `.flac`. Post-rename: `.flac` kept, `Song` idempotently inserted, `.partial` cleared. |
| **G. User cancellation races with worker takeover** | Serialized by `Isar.writeTxn`: if `cancelJob` commits first (`status = cancelled`), `W2`'s `claimForExecution` sees `cancelled` and returns `null`. If `W2` commits first, `cancelJob` sees `downloading`, sets `cancelled`, bumps `epoch++`, calls `cancelUniqueWork`, and `W2`'s `CancellationToken` / next `transitionState` aborts. | `cancelJob` clears `activeWorkerId = null`, `activeProcessBootId = null`. | `cancelJob` bumps `epoch++`, invalidating any in-flight `W2` epoch. | Deleted safely via `isSafePartialPath` once `status == cancelled`; never touches `Song`. |
| **H. Stale worker `W1` attempts Isar update after `W2` takes ownership** | `W2`'s `claimForExecution` already committed `activeWorkerId = W2`, `epoch = E+1`. `W1`'s `transitionState(..., expectedEpoch: E, expectedWorkerId: W1)` fails atomically. | `activeWorkerId == W2`, `Registry.isLive(W2) == true`. | `W1`'s `expectedEpoch` mismatch rejects write without bumping `epoch`. | `W1` aborts without touching `.partial` or `destinationPath`. |
| **I. WorkManager's database is temporarily unavailable** | Isar `writeTxn` (`claimForExecution` / `recoverInterruptedJobs`) still succeeds independently of WorkManager DB. | Determined from Isar (`activeProcessBootId`) + `ActiveWorkerRegistry`, without requiring `WorkInfo`. | Normal `epoch++` in Isar. | Preserved and reconciled normally; WorkManager enqueue is retried on next `dbInitializerProvider` / app resume. |
| **J. Force-stop followed by manual app relaunch** | OS Force-Stop kills process and purges WorkManager tasks. On manual launch, `dbInitializerProvider` runs `recoverInterruptedJobs`. | `oldBootId != newBootId` proves prior process died. `activeWorkerId` & `activeProcessBootId` cleared. | `epoch++` on recovery `downloading -> queued`, then `epoch++` when newly enqueued `W2` claims. | Preserved on disk; `downloadedBytes` reconciled; fresh WorkManager work enqueued (`KEEP`). |

---

## 6. Preserved Guarantees

This architecture strictly preserves all prior stage invariants:
- **Stage 5A.2:** `reconciling_library` is never claimable by `claimForExecution` and never reset while `destinationPath` or `partialPath` exists; `Song` insertion remains idempotent.
- **Stage 5B / 5B.1:** `Range: bytes=N-`, `If-Range` (`ETag`/`Last-Modified`), `Content-Range` / `Content-Length` validation, `200` restart, `416` + `FlacVerifier.verifyFile()` checks are untouched.
- **Stage 5C / 5C.1:** `nextRetryAt` and `RetryPolicy` remain authoritative; `retryCount` increments **only** when a `retrying` job is claimed into `downloading` (never on crash recovery); `Retry-After` and cancellation semantics are unchanged.
- **Atomic Isar Claims & Anti-Resurrection:** Single `Isar.writeTxn` CAS prevents double claims and guarantees `cancelled` jobs are never resurrected.
- **Single-Writer Partial File:** No worker opens `.partial` without holding the active Isar `(activeWorkerId, epoch)` lease.

---

## 7. Validation Requirements

### A. Windows / Desktop VM Tests (Fast, Deterministic, Real Isar)
1. **Same-process stopped-worker recovery:** Seed Isar `downloading` with `activeProcessBootId == currentBootId`, `activeWorkerId = W1`, and `isWorkerLive(W1) == false`; verify `claimForExecution(W2)` and `recoverInterruptedJobs()` both recover without waiting for process restart.
2. **Same-process live-worker protection:** Same setup with `isWorkerLive(W1) == true`; verify `claimForExecution(W2)` returns `null` and `recoverInterruptedJobs()` leaves `W1` untouched.
3. **Stale `W1` rejection after `W2` takeover:** `W1` holds `epoch = E`; `W2` reclaims (`epoch = E+1`, `activeWorkerId = W2`); verify `W1`'s `transitionState(expectedEpoch: E, expectedWorkerId: W1)` returns `false` and mutates zero fields.
4. **Simultaneous UI recovery and worker claim (cross-isolate Isar):** Run `recoverInterruptedJobs()` and `claimForExecution(W2)` concurrently across isolates; assert exactly one winner, consistent `epoch`, and `retryCount` unchanged on crash recovery.
5. **Cancellation racing ownership transfer:** Interleave `cancelJob()` with `claimForExecution(W2)` across isolates; verify `cancelled` is never resurrected and `.partial` is never left orphaned.
6. **Duplicate WorkRequest rejection:** Two concurrent `claimForExecution` calls (`W1`, `W2`) for the same `queued` job; verify exactly one succeeds and one returns `null`.

### B. Android Instrumented / On-Device Tests (Requires JDK 17 + Android SDK + Device/Emulator)
1. **Worker termination while process stays alive:** Trigger `FlacDownloadWorker` while `MainActivity` is foregrounded; simulate `onStopped()` (WorkManager test driver / constraint drop) and unhandled Kotlin exception; verify `ActiveWorkerRegistry` clears `W1`, `.partial` closes cleanly, and `W2` resumes from exact byte offset.
2. **Successor takeover in same process (`APPEND_OR_REPLACE`):** Induce transient HTTP 503 so `W1` transitions to `retrying` and enqueues `W2` (`BLOCKED` -> `ENQUEUED` -> `RUNNING`) while `MainActivity` stays alive; verify `W2` has a new UUID and increments `retryCount` once.
3. **Process death during transfer & finalization:** `adb shell am kill com.looper.music` mid-stream and during `reconciling_library`; verify cold WorkManager wake and `MainActivity` launch both recover cleanly without duplicate `Song` rows or corrupt `.flac` files.
4. **WorkManager `onStopped()` with incomplete Dart cleanup:** Simulate rapid cancellation during `doWork()`; verify `NonCancellable` cleanup unregisters `W1` and re-enqueues without leaving a stuck `downloading` job.
5. **Unique-work chain inspection:** Query `getWorkInfosForUniqueWork("flac:$jobId")` across `ENQUEUED`, `RUNNING`, `BLOCKED`, `SUCCEEDED`, `CANCELLED` transitions to confirm zero duplicate active workers.

---

## 8. Final Assessment

### 1. Recommended Ownership Protocol
Use **Persisted Isar Lease (`activeWorkerId`, `activeProcessBootId`, `claimedAt`) + `epoch` CAS + In-Process `ActiveWorkerRegistry`**, serialized by single `Isar.writeTxn` boundaries and WorkManager unique work (`"flac:$jobId"`, `ExistingWorkPolicy.APPEND_OR_REPLACE`).

### 2. Remaining Limitations
- **Same-process assumption:** `ActiveWorkerRegistry` and `processBootId` assume `MainActivity` and `FlacDownloadWorker` run in the single `com.looper.music` OS process (currently true in `AndroidManifest.xml`). Multi-process components would require cross-process liveness (e.g., Android `WorkManager` `WorkInfo` + OS PID/start-time checks).
- **WorkManager DB unavailability:** If WorkManager's internal SQLite DB is temporarily locked/unavailable, Isar recovery still succeeds, but background scheduling must be retried on next app lifecycle/startup pass.
- **Force-Stop:** Android Force-Stop purges WorkManager schedules until the user manually reopens the app, at which point `dbInitializerProvider` recovers via `oldBootId != currentBootId`.

### 3. Exact Schema Changes (`DownloadJob` in `lib/features/library/domain/models/models.dart`)
Add three nullable, backwards-compatible fields to `@collection class DownloadJob`:
- `String? activeWorkerId;`
- `String? activeProcessBootId;`
- `DateTime? claimedAt;`

### 4. Required Implementation Sequence
1. **Environment Unlock + 5D.2a POC Verification:** Provision JDK 17, Android SDK (`platforms;android-37`, `ndk;28.2.13676358`, `platform-tools`), and emulator/device; verify `FlacPocWorker` on Android.
2. **Stage 5D.2b-1 (Schema & Ownership Store):** Add `activeWorkerId`, `activeProcessBootId`, `claimedAt` to `DownloadJob`; update `transitionState` (`expectedWorkerId`, clear-ownership flag), `claimForExecution` (`workerId`, `processBootId`, `isWorkerLive` callback), and `recoverInterruptedJobs`; pass all Windows/Desktop Isar concurrency tests.
3. **Stage 5D.2b-2 (Android `ActiveWorkerRegistry` & `FlacDownloadWorker`):** Implement `processBootId` + `ActiveWorkerRegistry` in `LooperApplication`, `FlacDownloadWorker` (`onStopped()` + `NonCancellable` cleanup + `APPEND_OR_REPLACE`), and UI Isar observation on Android.
4. **Stage 5D.2b-3 (On-Device Verification):** Execute the full Android acceptance matrix on physical device/emulator.

### 5. Explicit Acceptance Criteria for Stage 5D.2b
Stage 5D.2b is **not** complete until:
- All Windows/Desktop Isar concurrency and stale-worker rejection tests pass.
- All Android instrumented/on-device tests (Section 7B) pass on a real Android device or emulator with zero duplicate partial-file writers, zero stuck `downloading` jobs after worker stop or process kill, zero resurrected `cancelled` jobs, and verified `.flac` playback/integrity.
