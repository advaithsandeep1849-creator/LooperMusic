# PHASE 5D.2A.10 — LOCK ORDERING, POISONED LOCK & ORPHAN CLEANUP AUDIT

**Repository:** `C:\Users\advai\.gemini\antigravity\scratch\Music-Research\Looper`  
**Milestone:** 5D.2a.10 (Design Only — No Source Code, Schema, Gradle, Manifest, or Test Edits)  
**WorkManager Version:** `androidx.work:work-runtime-ktx:2.10.0` (`android/app/build.gradle.kts`)  
**Inputs:** `PHASE_5D_2A_9_LOCK_LIFECYCLE_AND_CANCELLATION_AUDIT.md`, `lib/features/online/data/online_downloader.dart`, `lib/features/online/data/download_job_store.dart`

---

## 1. Resolving the Isar / Native Lock TOCTOU Race

Checking Isar authorization *before* acquiring the native lock creates a TOCTOU race if another actor mutates ownership between the check and lock acquisition. **Every mutating operation must follow this strict 6-step order:**

1. **Acquire Native Lock(s):** `jobMutex(jobId)` -> `pathMutex(canonicalPartialPath)` (always in that fixed global order; suspending `lock()` for `FlacDownloadWorker`, non-blocking `tryLock()` for UI recovery/orphan cleanup).
2. **Atomic Isar Authorization Check:** Read/verify in Isar while holding the native lock(s).
3. **Confirm Authorization:** Verify `status`, `activeWorkerId`, `activeProcessInstanceId`, `epoch`/`cancelEpoch`, `JobLockManager.isPoisoned(jobId) == false`, and operation-specific preconditions.
4. **Filesystem Operation (Outside Isar Txn):** Execute disk read/write/delete/rename while retaining the native lock(s).
5. **Revalidate & Commit in Isar:** Inside a short `Isar.writeTxn`, re-verify `epoch` and `activeWorkerId` did not change unexpectedly, then persist the new state/ownership.
6. **Release Native Lock(s):** Unlock in reverse order (`pathMutex` -> `jobMutex`) in `finally` only after Step 5 commits.

### Exact Ordering by Operation
- **Worker download writes (`W1`):** (1) Acquire `jobMutex(jobId)` -> `pathMutex(canonPath)` -> (2) `claimForExecution` in `Isar.writeTxn` (sets `W1`, `currentInstanceId`, `epoch = E`) -> (3) Confirm `status == downloading && !cancelled` -> (4) Open `IOSink` & stream bytes (aborting on `CancellationToken`) -> close `IOSink` -> (5) Commit `verifying`/`retrying`/`queued` in `Isar.writeTxn` checking `(W1, E)` -> (6) Release locks (unless `reconciling_library` continues under same lock).
- **Cancellation deletion:** (1) Hold/acquire `jobMutex(jobId)` -> `pathMutex(canonPath)` -> (2) Confirm `status == cancelled && activeWorkerId == actor && epoch == cancelEpoch` -> (3) Confirmed `IOSink` closed -> (4) Native `JobFileExecutor.deletePartial` (outside Isar txn) -> (5) Commit Phase 3 (`activeWorkerId = null`, `partialPath = null`, `downloadedBytes = 0`, `epoch++`) -> (6) Release locks.
- **Partial-to-final rename (`W1` `reconciling_library`):** (1) Retaining `W1`'s `jobMutex` -> `pathMutex` -> (2) Confirm `status == reconciling_library && activeWorkerId == W1 && epoch == E` (Stage 5A.2 write-ahead `destinationPath` & `partialPath` already persisted) -> (4) Native `JobFileExecutor.renamePartialToFinal` -> (5) Idempotent `Song` upsert + `status = completed`, clear `partialPath` & ownership, `epoch++` (never resets `downloadedBytes`) -> (6) Release locks.
- **Reconciliation recovery:** (1) `tryLock(jobMutex)` -> `tryLock(pathMutex)` -> (2) Claim `reconciling_library` in `Isar.writeTxn` (`oldInstanceId != currentInstanceId || !isLive`, setting `recoveryToken`, `epoch++`) -> (4) Stage 5A.2 `destExists` / `partialExists` check + `FlacVerifier` + native rename -> (5) Commit `Song` upsert + `completed` (or `queued` if neither file exists) + clear ownership -> (6) Release locks.
- **Orphan cleanup:** See Section 3.

### How Cancellation Invalidates `W1` While `W1` Holds the Lock
`cancelJob(jobId)` **never** acquires `jobMutex(jobId)` (so UI cancellation never blocks). It runs a short `Isar.writeTxn` setting `status = cancelled`, `epoch = E + 1` (`cancelEpoch`), **retaining `activeWorkerId = W1`**, and calls `WorkManager.cancelUniqueWork("flac:$jobId")`. `W1` is invalidated immediately by `onStopped()` (`CancellationToken`) AND by Step 5 `epoch` mismatch (`E != E + 1`). Any stale worker `W0` fails `(activeWorkerId == W0, epoch == expected)` in Step 5 and cannot mutate files.

---

## 2. Poisoned Job Lock Policy

1. **Distinguishing close failure from confirmed open handle:** `IOSink.close()` returning normally = **confirmed closed**. `IOSink.close()` throwing or exceeding a bounded close-wait (`sinkCloseTimeout`, e.g., 5 s) = **potentially open handle (`poisoned`)**.
2. **Process-lifetime hold:** When poisoned, `JobLockEntry.isPoisoned` becomes `true` and `jobMutex(jobId)` + `pathMutex(canonPath)` remain **locked for the remainder of the OS process lifetime** (no timeout-based lock stealing).
3. **Cancellation & retries while poisoned:** `cancelJob(jobId)` may still record `status = cancelled` (`cancelEpoch`), but `.partial` is **not** deleted and `activeWorkerId` is **not** cleared while poisoned. `claimForExecution` checks `JobLockManager.isPoisoned(jobId)` and **prohibits retries** until process restart (returning `Result.failure()` in WorkManager).
4. **UI reporting:** UI observes `JobLockManager.isPoisoned(jobId)` (exposed via MethodChannel/state) and surfaces `"Download stalled — restart app to recover"` instead of spinning retries.
5. **Startup recovery after restart:** A new OS process creates a fresh `processInstanceId` and empty `JobLockManager` (the Linux kernel closed all file descriptors of the dead process). `recoverInterruptedJobs()` sees `oldInstanceId != currentInstanceId` and safely recovers `downloading -> queued` (or completes `cancelled` deletion).
6. **Unrelated jobs:** Locks are strictly per-`jobId` and per-`canonicalPath`; a poisoned `jobA` never blocks `jobB`.
7. **Native `JobFileExecutor` failures:** If `deletePartial` or `renamePartialToFinal` throws `IOException`/`SecurityException` immediately, no handle is held open -> unlock normally and leave Isar state for retry. Only an indefinite hang marks the entry poisoned.

---

## 3. Orphan File Identity & Cleanup Safety

In `online_downloader.dart` (line 827), `.partial` paths are constructed as `${finalFile.path}.partial` (from sanitized title/artist), **not** from `jobId`. Therefore:
- A `.partial` filename does **not** encode `jobId`, and a later/re-enqueued job can map to the same canonical `.partial` path.
- **Orphan lock identity:** `JobLockManager` provides `pathMutex(canonicalPartialPath)` alongside `jobMutex(jobId)` (global lock order: `jobMutex` -> `pathMutex`).
- **Orphan cleanup protocol:**
  1. List files directly in `downloadDir`; reject any file failing `DownloadJobStore.isSafePartialPath(path, downloadDir)` (malformed filenames / path traversal are **never** deleted).
  2. Acquire `tryLock(pathMutex(canonPath))` (if contended, **skip**).
  3. Inside `pathMutex(canonPath)`, query Isar for **all** `DownloadJob`s referencing `canonPath` (or `${destinationPath}.partial == canonPath`).
     - If any non-terminal job references it, or `activeWorkerId != null`, or `> 1` job creates ambiguous ownership: **skip**.
     - If **no** Isar row references `canonPath` (missing row) OR only a `cancelled`/`failed` row with `activeWorkerId == null`: delete natively via `JobFileExecutor` while holding `pathMutex(canonPath)`, then unlock.
- **Preventing new job from claiming a path during orphan cleanup:** `enqueueLossless` / `W1` path assignment acquires `pathMutex(canonPath)` (suspending `lock` in `W1` before opening `.partial`), so `W1` cannot open `canonPath` while `cleanupOrphanPartials` is deleting it, and `cleanupOrphanPartials` skips if `W1` holds `pathMutex(canonPath)`.

---

## 4. Process Identity (`activeProcessInstanceId`)

- **Renamed from `processBootId` to `activeProcessInstanceId`** (represents an application OS-process instance, not an Android device reboot).
- Generated once in `LooperApplication.onCreate()` (`UUID.randomUUID().toString()`), shared by `MainActivity`, `FlacDownloadWorker`, `JobLockManager`, and `JobFileExecutor` in the single `com.looper.music` process.
- **Process death vs. worker stop:** `oldInstanceId != currentInstanceId` = old OS process died (Linux kernel closed all file descriptors, so a stale process can never retain filesystem authorization). `oldInstanceId == currentInstanceId && !ActiveWorkerRegistry.isLive(activeWorkerId)` = worker stopped/crashed in the live process.

---

## 5. Separate State Machines & Crash-Consistency Matrix

### State Machines
1. **Download Ownership:** `unowned (null)` -> `claimed (W1, instanceId, E)` -> `verifying (W1, E+1)` -> `reconciling_library (W1, E+2)` -> `completed (null, E+3)` | `retrying (null, E+1)` | `queued (null, E+1)`.
2. **Cancellation:** `active (W1, E)` -> `cancel_requested (cancelled, W1 retained, cancelEpoch = E+1)` -> `cleanup_committed (cancelled, null, E+2)`. Repeated `cancelJob` on `cancelled` is a no-op (`epoch` unchanged).
3. **Reconciliation:** `reconciling_library (W1, E)` -> [native rename] -> [idempotent `Song` upsert] -> `completed (null, E+1)`. Never resets `downloadedBytes` on success.
4. **Poisoned Lock:** `locked (W1)` -> [`IOSink.close()` throws/times out] -> `poisoned (locked for process lifetime, retries blocked)` -> [OS process restart: new `processInstanceId`] -> `recovered_by_startup (unowned)`.

### Crash-Consistency Matrix

| Protocol & Crash Point | Disk State | Isar State | Recovery Action |
| :--- | :--- | :--- | :--- |
| **Worker write crash** | Partial bytes on disk | `downloading`, `W1`, `oldInstanceId` | New process (`oldInstanceId != newInstanceId`) reconciles `downloadedBytes` -> `queued`. |
| **Cancel before / during / after unlink (pre-commit)** | `.partial` present or absent | `cancelled`, `W1`, `oldInstanceId` | Recovery acquires `jobMutex` -> `pathMutex`, idempotent delete, commits `null` owner + `epoch++`. |
| **Rename pre-rename / post-rename crash** | `.partial` OR `.flac` | `reconciling_library`, `W1`, `oldInstanceId` | Recovery claims `reconciling_library`, runs Stage 5A.2 (`destExists` -> `Song` -> `completed`; `partialExists` -> verify & rename -> `Song` -> `completed`). |
| **Orphan cleanup crash** | `.partial` present or absent | No referencing row | Next `cleanupOrphanPartials` under `pathMutex` deletes if still unreferenced. |

---

## 6. Required Test Plan

### A. Windows (Real Isar)
1. **Lock-before-Isar ordering & ownership change while waiting:** Simulate `W2` waiting while `W1` transitions to `cancelled`/`completed`; `W2` sees updated state after acquiring lock and aborts cleanly.
2. **Cancellation racing write & deletion:** `cancelJob` during active write and during cleanup; repeated `cancelJob` preserves `cancelEpoch`.
3. **Stale worker rename:** `W0` with old `epoch` fails `reconciling_library -> completed`.
4. **Orphan cleanup races & edge cases:** Missing Isar row, malformed filename (`!isSafePartialPath`), ambiguous >1 row match, and new job creation racing `pathMutex`.
5. **Multi-job concurrency:** `jobA` and `jobB` run concurrently without blocking.

### B. Android Instrumented / On-Device (JDK 17 + Android SDK + Device/Emulator)
1. **Engine destruction during native `JobFileExecutor` delete/rename:** Verify Kotlin completes op and unlocks cleanly.
2. **`IOSink` close failure / timeout -> Poisoned lock:** Verify `jobA` stays poisoned (retries blocked, UI notified) while `jobB` runs normally, and process restart (`adb shell am kill`) recovers `jobA`.
3. **Process death during every FS protocol** (write, cancel delete, rename, orphan cleanup).

---

## 7. Final Report Summary

- **Schema Additions (`DownloadJob`):** `String? activeWorkerId;`, `String? activeProcessInstanceId;`, `DateTime? claimedAt;`, `bool workManagerEnqueuePending = false;`.
- **Unresolved Risks:** (1) WorkManager 2.10.0 `setInitialDelay` anchor on `BLOCKED` successors, (2) cross-engine Isar `watch()` delivery on Android, (3) JDK 17 / Android SDK provisioning on host.
- **Acceptance Criteria:** Stage 5A.2, 5B.1, 5C.1, and Desktop execution unchanged; all Windows and Android tests above pass on real Android hardware/emulator.

**Stopped for review. No source code, schema, Gradle, manifest, or test files were modified.**
