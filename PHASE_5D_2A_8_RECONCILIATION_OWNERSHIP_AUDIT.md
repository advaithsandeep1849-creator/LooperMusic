# PHASE 5D.2A.8 — RECONCILIATION OWNERSHIP & FILESYSTEM ATOMICITY AUDIT

**Repository:** `C:\Users\advai\.gemini\antigravity\scratch\Music-Research\Looper`  
**Milestone:** 5D.2a.8 (Design Only — No Source Code, Schema, Gradle, Manifest, or Test Edits)  
**WorkManager Version:** `androidx.work:work-runtime-ktx:2.10.0` (`android/app/build.gradle.kts`)  
**Inputs:** `PHASE_5D_2A_7_OWNERSHIP_AND_RETRY_HANDOFF_DESIGN.md`, `PHASE_5D_2A_6_CANCELLATION_EXECUTOR_ISOLATION_AUDIT.md`

---

## 1. Retaining Ownership Through Library Reconciliation

Stage 5D.2a.7 cleared `activeWorkerId`, `activeProcessBootId`, and `claimedAt` on `verifying -> reconciling_library`, leaving a window where UI or startup recovery could race `W1` during `.partial -> .flac` rename or `Song` insertion.

### Corrected Reconciliation Ownership Protocol
1. **`verifying -> reconciling_library` retains ownership:**
   - `transitionState` sets `status = reconciling_library`, persists `destinationPath` & `partialPath`, increments `epoch++`, and **retains `activeWorkerId = W1`, `activeProcessBootId = currentBootId`, `claimedAt`**.
2. **Exclusive execution by `W1`:**
   - Holding `jobMutex(jobId)` and `(W1, epoch)`, `W1` performs the Stage 5A.2 rename `.partial -> .flac` **outside** an Isar transaction, then inserts/upserts `Song` and transitions `reconciling_library -> completed` (which clears `activeWorkerId = null`, `activeProcessBootId = null`, `claimedAt = null`, `partialPath = null`, `epoch++`).
3. **Recovery takeover (only after owner death/exit):**
   - UI/startup `recoverInterruptedJobs()` **must NOT** touch `reconciling_library` while `job.activeWorkerId != null && job.activeProcessBootId == currentBootId && ActiveWorkerRegistry.isLive(job.activeWorkerId)`.
   - Only after acquiring `jobMutex(jobId)` (non-blocking `tryLock`) AND confirming `activeWorkerId == null || oldBootId != currentBootId || !isLive(oldWorker)` does recovery claim `reconciling_library` in `Isar.writeTxn` (`activeWorkerId = recoveryToken`, `activeProcessBootId = currentBootId`, `epoch++`), perform the Stage 5A.2 filesystem/Song reconciliation, and release ownership on `completed` (or `queued` if both files are missing).
4. **When the job becomes safe for another actor:** Only after `status == completed` (ownership `null`, `epoch++`) **or** after the previous owner process is dead (`oldBootId != currentBootId`) / exited (`!isLive`) and the new actor holds `jobMutex(jobId)` + committed Isar ownership.

---

## 2. Two-Phase Filesystem / Isar Protocol (No File Ops Inside Isar Txns)

Deleting or renaming files inside `Isar.writeTxn` is prohibited. Every destructive/mutating filesystem operation uses a **three-step, two-phase protocol** while holding `jobMutex(jobId)`:

1. **Step 1 — Authorize (Short Isar Read/Txn):** Under `jobMutex(jobId)`, verify `job.status == cancelled && job.activeWorkerId == actorId && job.epoch == expectedCancelEpoch` (or `reconciling_library` for rename). Capture `partialPath` / `destinationPath`.
2. **Step 2 — Filesystem Op (Outside Isar Txn):** Close `IOSink` (if worker), then delete `.partial` (if `isSafePartialPath(partialPath)` and `File(partialPath).existsSync()`) or rename `.partial -> .flac`. Missing `.partial` on retry of deletion is treated as success (**idempotent**).
3. **Step 3 — Commit (Short Isar Txn):** Re-verify `job.epoch == expectedCancelEpoch && job.activeWorkerId == actorId` in `Isar.writeTxn`, then clear `activeWorkerId = null`, `activeProcessBootId = null`, `claimedAt = null`, `partialPath = null`, `downloadedBytes = 0`, and increment `epoch++`.

### Filesystem / Isar Crash-Window Matrix

| Crash Point | Disk State | Isar State | Recovery Action (Idempotent) |
| :--- | :--- | :--- | :--- |
| **Before deletion** | `.partial` exists | `cancelled`, `activeWorkerId = W1`, `oldBootId` | New process acquires `jobMutex`, claims cleanup (`oldBootId != newBootId`), deletes `.partial`, commits Step 3. |
| **During / after deletion, before Step 3 commit** | `.partial` deleted | `cancelled`, `activeWorkerId = W1`, `oldBootId` | New process acquires `jobMutex`, checks `existsSync() == false` (no-op), commits Step 3 (`activeWorkerId = null`, `partialPath = null`, `epoch++`). |
| **After Step 3 commit** | `.partial` deleted | `cancelled`, `activeWorkerId = null`, `partialPath = null` | Cleanup complete; safe for future re-enqueue. |
| **During `reconciling_library` (before vs after rename)** | `.partial` OR `.flac` exists | `reconciling_library`, `activeWorkerId = W1`, `oldBootId` | Recovery claims `reconciling_library`, runs Stage 5A.2 (`destExists` -> idempotent `Song` insert -> `completed`; `partialExists` -> verify & rename -> `Song` -> `completed`). |

---

## 3. Single Serialization Mechanism for All Android File Actors

A registry check followed by a filesystem operation has a TOCTOU race if a worker registers/claims in between. Therefore, **all Android file actors in `com.looper.music` share one native `JobLockManager` in `LooperApplication`**:

| Android Actor | Isolate / Layer | Lock Acquisition | Behavior if Contended | Download Execution Allowed? |
| :--- | :--- | :--- | :--- | :--- |
| **`FlacDownloadWorker`** | Background Kotlin + Dart | `acquireBlocking(jobId, W1)` | Waits for unwinding cleanup (`NonCancellable` sink close) | **Yes** (sole executor) |
| **UI Startup / Resume Recovery** | UI Dart -> MethodChannel `com.looper.music/job_lock` | `tryAcquire(jobId, uiToken)` | Immediately skips `jobId` (never blocks UI thread) | **No** |
| **Orphan `.partial` Cleanup** | UI Dart -> `job_lock` | `tryAcquire(jobId, uiToken)` | Skips any file whose `jobId` is locked or has active Isar row | **No** |
| **Dead-Owner Cancellation Cleanup** | UI Dart -> `job_lock` | `tryAcquire(jobId, uiToken)` | Skips if `W1` still holds lock (`W1` cleans up on unwind) | **No** |
| **Reconciliation Recovery** | UI Dart -> `job_lock` | `tryAcquire(jobId, uiToken)` | Skips if `W1` holds lock (`W1` finishes reconciliation) | **No** |

- **Bridge Ownership & Failure Behavior:** `releaseJobLock(jobId, token)` unlocks **only** if `entry.holderToken == token`. If the UI `FlutterEngine` is destroyed while holding a `tryAcquire` recovery lock, `MainActivity` / engine teardown releases locks matching `uiToken` (safe because UI never opens `.partial` for download writes). If the MethodChannel call fails/throws, UI recovery **aborts** the filesystem operation for that job (fail-safe: never touch files without holding the lock).

---

## 4. Cross-Isolate Isar Watcher & Scheduler-Only Timer Verification

**Do not assume cross-isolate `watch()` behavior without testing it on the actual Isar instance.**

### Required Isar Watcher Test Plan (Desktop Multi-Isolate + Android Dual-Engine)
1. **Headless write -> Foreground UI `watch()`:** Headless isolate commits `workManagerEnqueuePending = true` + `retrying`; assert foreground UI isolate's `watch(fireImmediately: true)` fires and calls `WorkManagerScheduler.ensureEnqueued(KEEP)` then clears the flag.
2. **UI absent during write:** Headless isolate commits `workManagerEnqueuePending = true` while UI is closed; next UI startup reconciles via `dbInitializerProvider`.
3. **Repeated WorkManager enqueue failures while UI stays foregrounded:** Mock `WorkManagerScheduler` to fail 3 times; assert UI `WorkManagerReconciler` runs a **scheduler-only** backoff timer (`Timer` calls **only** `WorkManagerScheduler.ensureEnqueued(KEEP)`, **never** `_pumpQueue()` or `OnlineDownloader` download methods) and clears `workManagerEnqueuePending` on the 4th attempt.
4. **Concurrent reconciliation attempts:** Trigger `watch()` and startup/resume reconciliation simultaneously; assert `Isar.writeTxn` + `KEEP` yields one `WorkRequest` and clean flag clear.
5. **Enqueue succeeds, flag clear fails:** `ensureEnqueued(KEEP)` succeeds, `markWorkManagerEnqueued` throws; next pass calls `KEEP` (WorkManager no-op) and clears flag.
6. **Engine destroyed mid-reconciliation:** Destroy UI or headless engine mid-step; `workManagerEnqueuePending` stays `true` in Isar and recovers on next launch.

---

## 5. Tightened Cancellation Authorization Model

Three distinct values prevent stale workers from ever deleting a newer attempt's `.partial`:
1. **`downloadEpoch` (`E`):** Held by `W1` during `downloading -> verifying -> reconciling_library`. Invalidated (`E -> E + 1`) by `cancelJob()`.
2. **`cancelEpoch` (`E + 1`):** Committed by `cancelJob()` along with `status = cancelled` while retaining `activeWorkerId = W1`.
3. **Dedicated Cleanup Authorization (`activeWorkerId == W1 && status == cancelled && epoch == cancelEpoch`):**
   - `W1` cannot run `finalizeCancellationCleanup` using its old `downloadEpoch = E` (which was invalidated); it must re-read `cancelEpoch` (`status == cancelled && activeWorkerId == W1`) while holding `jobMutex(jobId)`.
   - Phase 3 increments `epoch` to `E + 2` and sets `activeWorkerId = null`.
   - If a new attempt `W2` later claims the job (`activeWorkerId = W2`, `status = downloading`, `epoch = E + 3`), any stale `W1` check fails `status == cancelled && activeWorkerId == W1` atomically and cannot touch `W2`'s `.partial`.

---

## 6. State-Transition & Ownership Tables

### State-Transition Table (Reconciliation & Cancellation)

| From | Event | Guard (`Isar.writeTxn`) | To | `activeWorkerId` / `bootId` | `epoch` |
| :--- | :--- | :--- | :--- | :--- | :--- |
| `verifying` | `W1` enters finalization | `epoch == E && activeWorkerId == W1` | `reconciling_library` | **Retained (`W1`, `bootId`)** | `+1` |
| `reconciling_library` | `W1` finishes rename + `Song` | `epoch == E && activeWorkerId == W1` | `completed` | Cleared (`null`) | `+1` |
| `reconciling_library` | Recovery claims dead owner | `activeWorkerId == null \|\| oldBootId != bootId \|\| !isLive` | `reconciling_library` | Set `recoveryToken`, `bootId` | `+1` |
| `reconciling_library` | Recovery finishes Stage 5A.2 | `epoch == E && activeWorkerId == recoveryToken` | `completed` (or `queued` if files missing) | Cleared (`null`) | `+1` |
| `downloading`/`verifying` | `cancelJob()` | `status != completed && status != reconciling_library` | `cancelled` | **Retained (`W1`, `bootId`)** | `+1` (`cancelEpoch`) |
| `cancelled` | `W1` Phase 3 after disk unlink | `status == cancelled && activeWorkerId == W1 && epoch == cancelEpoch` | `cancelled` | Cleared (`null`) | `+1` |

### Ownership & Lock Table

| Resource | Lock | Persisted Owner | Release Condition |
| :--- | :--- | :--- | :--- |
| `.partial` / `.flac` for `jobId` | `LooperApplication.jobMutex(jobId)` | `DownloadJob.activeWorkerId` + `activeProcessBootId` | Sink closed + Phase 3 Isar commit (or process death -> `oldBootId != newBootId`) |

---

## 7. Explicit Acceptance Criteria & Remaining Risks

### Acceptance Criteria for Stage 5D.2b
- Stage 5A.2, 5B.1, 5C.1, and Desktop behavior remain unchanged.
- All Windows multi-isolate Isar watcher tests (Section 4) and two-phase cancellation/reconciliation tests pass.
- All Android instrumented/on-device tests (JDK 17 + Android SDK `platforms;android-37` + `ndk;28.2.13676358` + `adb`) pass, proving `JobLockManager` cross-engine serialization, `APPEND_OR_REPLACE` timing, `STOP_REASON_TIMEOUT`, and crash-safe `reconciling_library`.

### Remaining Risks
1. **Cross-isolate Isar `watch()` latency/delivery across two `FlutterEngine`s on Android** -> Must be verified by Android dual-engine test in Section 4.
2. **WorkManager 2.10.0 `setInitialDelay` anchor on `BLOCKED` successors** -> Must be verified by instrumented test.
3. **Android SDK/JDK environment missing on current host** -> Must be provisioned before Stage 5D.2b on-device validation.

**Stopped for review. No source code, schema, Gradle, manifest, or test files were modified.**
