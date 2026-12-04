# PHASE 5D.2B STEP 3.1 — NATIVE WORKMANAGER WORKER FOUNDATION

**Repository:** `C:\Users\advai\.gemini\antigravity\scratch\Music-Research\Looper`  
**Milestone:** Step 3.1 (Native WorkManager Worker Foundation Only — No Download Execution or Scheduling Integration)  
**Approved Design Reference:** `PHASE_5D_2A_13_2_FINAL_OWNERSHIP_CORRECTIONS.md`

---

## 1. Files Created & Modified
- **Created (`android/app/src/main/kotlin/com/looper/music/flac/`):**
  - `FlacWorkerCoordinator.kt` — Pure-Kotlin lifecycle coordinator implementing job-ID validation (`isValidJobId`), unique work name (`"flac:$jobId"`), poisoned/duplicate checks, per-job native lock acquisition (`jobLockManager.acquireJobAndPath`) *before* registering worker/cancellation identity, `ExecutionDelegate` placeholder hook, `StopKind` (`WORKMANAGER_INTERRUPTION` vs `USER_CANCELLATION`), and idempotent `NonCancellable` cleanup.
  - `FlacDownloadWorker.kt` — Production `CoroutineWorker` subclass wiring `LooperApplication` singletons (`processInstanceId`, `activeWorkerRegistry`, `jobLockManager`, `cancellationSignalRegistry`) to `FlacWorkerCoordinator`, with a clearly scoped Step 3.1 placeholder execution body (`placeholderOnly = true`) and lightweight `onStopped()`.
- **Created (`android/app/src/test/kotlin/com/looper/music/flac/`):**
  - `FlacWorkerCoordinatorTest.kt` — JVM unit tests covering invalid/missing job IDs, duplicate live worker rejection, lock contention serialization, worker stop during initialization (without deleting `.partial`), cleanup after initialization failure, idempotent repeated cleanup, and user cancellation vs WorkManager interruption + poisoned quiescence lock.

---

## 2. Lifecycle Design
1. **Input & Pre-Lock Validation:** `FlacWorkerCoordinator.execute()` rejects null, blank, whitespace/control-containing, or oversized (`> 256` chars) `jobId`s, poisoned jobs (`jobLockManager.isPoisoned`), and duplicate live workers (`activeWorkerRegistry.isLiveForJob`) before acquiring any lock.
2. **Lock-First Ordering:** Acquires `jobLockManager.acquireJobAndPath(jobId, null, workerId)` *before* registering in `ActiveWorkerRegistry` and `CancellationSignalRegistry`.
3. **`onStopped()` & Stop Distinction:** `onStopped()` is lightweight (sets `stoppedFlag`, records `StopKind.WORKMANAGER_INTERRUPTION` vs `USER_CANCELLATION`, calls `activeWorkerRegistry.markStopping`, and signals `cancellationSignalRegistry.signalCancelled`). It **never** deletes `.partial` files.
4. **Bounded `NonCancellable` Idempotent Cleanup:** `cleanupIdempotent` (`AtomicBoolean.compareAndSet(false, true)`) runs under `withContext(NonCancellable)`, awaits bounded `quiescenceTimeoutMs` (5,000 ms) if a transfer was active, marks the lock **poisoned** (`jobLockManager.markPoisoned`) if quiescence fails/times out during an active transfer, calls `delegate.destroyEngine()`, unregisters from `CancellationSignalRegistry` and `ActiveWorkerRegistry`, and releases `JobLockManager` only after cleanup completes and only if not poisoned.

---

## 3. Verification & Environment Status
- **Android tooling check:** `java: missing` (`adb` and `ANDROID_HOME` also unavailable). **Kotlin compilation and JVM/instrumented Android test execution (`FlacWorkerCoordinatorTest.kt`, `FlacDownloadWorker.kt`) remain BLOCKED.**
- **`flutter analyze`:** **Passed** — `No issues found! (ran in 15.3s)`.
- **Targeted Stage 5 Dart/Isar Tests (`flutter test -j 1 test/isar_ownership_and_reservation_test.dart test/isar_download_job_store_test.dart test/download_job_store_test.dart test/retry_policy_and_scheduler_test.dart test/flac_verifier_test.dart`):** **64 passed, 0 failed**.

---

## 4. Unresolved Issues & Next Step
- Android Kotlin compilation and execution of `FlacWorkerCoordinatorTest.kt` require JDK 17 and Android SDK/Gradle on this host.
- **Stopped after Step 3.1 for review. Step 3.2 (headless `FlutterEngine` initialization & Dart execution bridge) has not been started.**
