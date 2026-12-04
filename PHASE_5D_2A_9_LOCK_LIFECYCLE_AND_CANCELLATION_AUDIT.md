# PHASE 5D.2A.9 — NATIVE LOCK LIFECYCLE & IDEMPOTENT CANCELLATION AUDIT

**Repository:** `C:\Users\advai\.gemini\antigravity\scratch\Music-Research\Looper`  
**Milestone:** 5D.2a.9 (Design Only — No Source Code, Schema, Gradle, Manifest, or Test Edits)  
**WorkManager Version:** `androidx.work:work-runtime-ktx:2.10.0` (`android/app/build.gradle.kts`)  
**Inputs:** `PHASE_5D_2A_8_RECONCILIATION_OWNERSHIP_AUDIT.md`

---

## 1. Resolving Engine Destruction While Holding a Recovery Lock

### Approach Comparison: Dart-Held Lease vs. Native Kotlin `JobFileExecutor`
| Dimension | Option A: Dart-Held MethodChannel Lock Lease | Option B: Native Kotlin `JobFileExecutor` on `ApplicationScope` (Recommended) |
| :--- | :--- | :--- |
| **Engine destroyed mid-FS op** | **Unsafe:** Dart `finally { releaseJobLock() }` never runs; Kotlin cannot know if Dart's async `File.delete()`/`rename()` finished or is still running. | **Safe:** Kotlin acquires `JobLockManager`, runs the FS op on `ApplicationScope + Dispatchers.IO`, and unlocks in Kotlin `finally` — independent of `FlutterEngine` lifetime. |
| **Lost MethodChannel response** | **Unsafe:** Lock is acquired in Kotlin, response lost, Dart never unlocks -> permanent lock leak. | **Safe:** Lock is acquired, used, and released inside one native coroutine block; lost MethodChannel response never leaks a lock. |
| **In-flight op tracking** | Fragile across isolate boundaries. | `JobLockManager` + `ApplicationScope` directly tracks in-flight FS ops in Kotlin. |

**Decision:** Adopt **Option B (`JobFileExecutor`)** for all Android mutating filesystem operations (`deletePartial`, `renamePartialToFinal`, `cleanupOrphanPartial`).
- `FlacDownloadWorker` holds `JobLockManager` for its entire `doWork()` (including `NonCancellable` sink close and `JobFileExecutor` rename/delete).
- UI recovery (`recoverInterruptedJobs`, `cleanupOrphanPartials`, dead-owner cleanup) invokes `JobFileExecutor` over `MethodChannel("com.looper.music/job_file_ops")`. Kotlin performs `tryAcquire(jobId, opToken)` -> FS op -> `release` in one native block. If `FlutterEngine` is destroyed mid-call, the FS op still completes safely before unlocking, and Isar reconciles idempotently on next wake.
- If `JobFileExecutor` cannot verify completion (e.g., FS call throws), `JobLockManager` releases **only** after the native FS call returns/throws (never while an FS call is still executing), and Isar state is left intact for idempotent retry.

---

## 2. Native `JobLockManager` Contract

Owned by `LooperApplication` (`applicationContext as LooperApplication`) in the single `com.looper.music` OS process (verified: no `android:process` in `AndroidManifest.xml`).

1. **Coroutine-Aware Concurrency:** Uses `kotlinx.coroutines.sync.Mutex` per `jobId` (`ConcurrentHashMap<String, JobLockEntry>`), **never** blocking OS threads (`synchronized`/`ReentrantLock`). Prevents WorkManager worker-thread starvation across concurrent jobs (`jobA` never blocks `jobB`).
2. **Token Semantics:** `JobLockEntry(mutex: Mutex, holderToken: AtomicReference<String?>, unclosedSink: AtomicBoolean)`. Unlocking requires `holderToken.compareAndSet(token, null)` before `mutex.unlock()`.
3. **Cancellation While Waiting:** `FlacDownloadWorker` calls suspending `mutex.lock()`, which immediately throws `CancellationException` if WorkManager cancels the worker while waiting — no leaked lock, no thread pinned.
4. **Timeout Policy:** `JobFileExecutor` (UI recovery) uses non-blocking `tryLock()` (returns `busy` immediately if contended). `FlacDownloadWorker` uses suspending `lock()` without any timeout. **No timeout ever steals or transfers lock ownership.**
5. **Re-entrancy:** **Non-reentrant.** Workers acquire the lock once at `doWork()` entry; `JobFileExecutor` calls from inside `W1` pass `W1`'s already-held token (verified via `holderToken.get() == W1`) rather than re-locking `mutex`.
6. **Exception Release:** Always unlocks in `finally`, **except** when `W1`'s `IOSink.close()` failed/hung (`unclosedSink == true`), in which case `JobLockManager` keeps the lock held for the process lifetime so `W2` cannot write to an open handle.
7. **Lost MethodChannel Response:** Native `acquire -> FS op -> release` runs atomically on `ApplicationScope`; a dropped MethodChannel reply cannot leak a lock.
8. **Single-Process Proof:** Both `FlacDownloadWorker` and `MainActivity` obtain `JobLockManager` from the same `LooperApplication` singleton; a registry check alone is never used without `JobLockManager`.

---

## 3. Idempotent Cancellation State Machine

| Scenario | Guard (`Isar.writeTxn`) | Behavior | `epoch` | Ownership |
| :--- | :--- | :--- | :--- | :--- |
| **1. First `cancelJob(jobId)` (unowned)** | `status in {queued, retrying, failed}` & `activeWorkerId == null` | Sets `status = cancelled`, `nextRetryAt = null`, `workManagerEnqueuePending = false`; calls `cancelUniqueWork`. | `+1` (`cancelEpoch`) | Remains `null` |
| **2. First `cancelJob(jobId)` (owned by `W1`)** | `status in {downloading, verifying}` & `activeWorkerId == W1` | Sets `status = cancelled`, `nextRetryAt = null`, `workManagerEnqueuePending = false`; **retains `activeWorkerId = W1, bootId, claimedAt`**; calls `cancelUniqueWork`. | `+1` (`cancelEpoch`) | **Retained (`W1`)** |
| **3. Repeated `cancelJob(jobId)`** | `status == cancelled` | **Idempotent no-op:** returns current `epoch` without incrementing `epoch` or modifying `activeWorkerId`. | Unchanged | Unchanged |
| **4. Cancel while `W1` is cleaning up** | `status == cancelled` | No-op; `W1` completes `sink.close()`, native `JobFileExecutor.deletePartial`, and Phase 3 `finalizeCancellationCleanup`. | Unchanged until Phase 3 (`+1`) | Cleared by Phase 3 |
| **5. Cancel racing with recovery** | Serialized by `Isar.writeTxn` | If `cancelJob` wins first, recovery sees `cancelled` and only deletes if `activeWorkerId == null` or dead owner. If recovery claimed `downloading` first, `cancelJob` retains `recoveryToken` until recovery releases. | `+1` | Retained until holder finishes |
| **6. Cancel after ownership released** | `status == cancelled && activeWorkerId == null` | No-op; any orphan `.partial` deleted via `JobFileExecutor` under `JobLockManager`. | Unchanged | `null` |
| **7. Cancel while `reconciling_library`** | `status in {reconciling_library, completed}` | Stage 5A.2 rule: no-op; returns current `epoch`. | Unchanged | Retained by `W1` until `completed` |

**Stale-Worker Proof:** `finalizeCancellationCleanup` requires `(status == cancelled && activeWorkerId == W1 && activeProcessBootId == currentBootId && epoch == cancelEpoch)`. Once Phase 3 sets `activeWorkerId = null` and `epoch = cancelEpoch + 1`, `W1`'s authorization is permanently revoked. A later attempt `W2` has `status == downloading` and `activeWorkerId == W2`, so a stale `W0` can never pass the guard or acquire `JobLockManager`.

---

## 4. Separate Filesystem Protocols (Two-Phase, Outside Isar Txns)

| Protocol | Pre-FS Isar Guard | Native `JobFileExecutor` Op (Outside Isar Txn) | Post-FS Isar Commit | Crash-Boundary Recovery |
| :--- | :--- | :--- | :--- | :--- |
| **1. Cancellation Deletion** | `status == cancelled && activeWorkerId == actor && epoch == cancelEpoch` | Close `IOSink` (if `W1`), delete `.partial` if `isSafePartialPath` & exists (missing = ok) | `status = cancelled`, clear `activeWorkerId/bootId/claimedAt/partialPath`, `downloadedBytes = 0`, `epoch++` | Before/during/after delete: `oldBootId != newBootId` -> recovery re-runs idempotent delete + commit. |
| **2. Partial-File Rename (`W1`)** | `status == reconciling_library && activeWorkerId == W1 && epoch == E` (Stage 5A.2 `destinationPath` & `partialPath` persisted) | `renamePartialToFinal(partialPath, destinationPath)` | Upsert `Song` + `status = completed`, clear `partialPath` & ownership, `epoch++` *(no `downloadedBytes = 0` or `cancelled` reset)* | Pre-rename crash: `.partial` exists -> verify & rename. Post-rename crash: `.flac` exists -> idempotent `Song` upsert -> `completed`. |
| **3. Reconciliation Recovery** | Claim `reconciling_library` (`activeWorkerId == null \|\| deadOwner`) with `recoveryToken`, `epoch++` | Check `destExists` / `partialExists`; if `partialExists`, verify (`FlacVerifier`) & `renamePartialToFinal` | `destExists`/`partialExists`: upsert `Song` + `completed` + clear `partialPath` & ownership. Neither exists: reset `queued`, `downloadedBytes = 0`, clear paths & ownership. | Idempotent at every step; Stage 5A.2 preserved. |
| **4. Orphan Cleanup** | List `.partial`s; confirm no non-terminal `DownloadJob` references path (or `cancelled`/`failed` with `activeWorkerId == null`) | `tryAcquire(jobId)` -> `deleteIfUnreferenced(partialPath)` | None (or clear `partialPath = null` if terminal row still referenced it) | If contended by `JobLockManager`, skip safely. |

---

## 5. Required Test Plan & Acceptance Criteria

### A. Windows Concurrency Tests (Real Isar)
1. **Idempotent cancellation:** Repeated `cancelJob()` calls leave `epoch` and `activeWorkerId` unchanged; `finalizeCancellationCleanup` succeeds once and rejects a second call.
2. **Cancellation racing recovery & stale worker:** Interleave `cancelJob()`, `recoverInterruptedJobs()`, and `claimForExecution(W2)`; verify `W0` cannot delete `W2`'s `.partial`.
3. **Separate FS protocols:** Verify `reconciling_library -> completed` preserves `downloadedBytes` and `Song`, while cancellation resets `downloadedBytes = 0`.
4. **Cross-isolate Isar watcher (`workManagerEnqueuePending`):** Verify all 6 watcher/scheduler-only retry cases from Stage 5D.2a.8.

### B. Android Instrumented & On-Device Tests (JDK 17 + Android SDK + Device/Emulator)
1. **Engine destruction during FS ops & lost MethodChannel response:** Trigger `JobFileExecutor.deletePartial` / `renamePartialToFinal` and destroy `FlutterEngine` mid-call; verify Kotlin completes FS op, unlocks `JobLockManager`, and leaks zero locks.
2. **Worker cancellation while waiting for lock:** `W1` holds `JobLockManager`; `W2` awaits `lock()`; cancel `W2` (`onStopped()`) -> verify `W2` throws `CancellationException` immediately without starving threads.
3. **Contention & multi-job concurrency:** Two workers contending on `jobA` serialize cleanly; `jobA` and `jobB` execute concurrently without cross-job blocking or WorkManager thread starvation.
4. **Process death while native lock held:** `adb shell am kill` mid-transfer / mid-`reconciling_library` -> verify `oldBootId != newBootId` recovers cleanly.

### C. Acceptance Criteria & Unresolved Risks
- **Acceptance:** Stage 5A.2, 5B.1, 5C.1, and Desktop execution remain unchanged; all Windows and Android tests above pass on real Android hardware/emulator.
- **Unresolved Risks:** (1) WorkManager 2.10.0 `setInitialDelay` anchor on `BLOCKED` successors, (2) cross-engine Isar `watch()` delivery latency on Android, (3) JDK 17 / Android SDK provisioning on current host.

**Stopped for review. No source code, schema, Gradle, manifest, or test files were modified.**
