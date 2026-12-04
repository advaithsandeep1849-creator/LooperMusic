# Stage 5D.2b — Step 3.1.1: Native Worker Lifecycle Safety Audit

## 1. Executive Summary

This audit reviews and hardens the Step 3.1 native Android worker lifecycle implementation across `FlacWorkerCoordinator.kt`, `FlacDownloadWorker.kt`, `ActiveWorkerRegistry.kt`, `JobLockManager.kt`, `CancellationSignalRegistry.kt`, `JobFileExecutor.kt`, `LooperApplication.kt`, and `FlacWorkerCoordinatorTest.kt`.

### Key Findings & Remediations
1. **Post-lock revalidation & atomic registration**: `FlacWorkerCoordinator.execute()` previously performed liveness checks only before acquiring the per-job lock and used non-atomic `ActiveWorkerRegistry.register()`. It now revalidates `stoppedFlag`, `jobLockManager.isPoisoned(jobId)`, and `activeWorkerRegistry.isLiveForJob(jobId)` **after** lock acquisition, and uses a new synchronized `ActiveWorkerRegistry.tryRegister()` so two concurrent workers cannot both register or execute.
2. **Pre-coordinator `onStopped()` race & monotonic stop classification**:
   - `FlacDownloadWorker` now records `stoppedBeforeCoordinator` so an `onStopped()` arriving before `coordinator` assignment in `doWork()` is never lost.
   - `FlacWorkerCoordinator` now uses `AtomicReference<StopKind>` with `StopKind.PROCESS_DEATH` added, preventing concurrent `onStopped(..., isUserCancelled = false)` calls from downgrading `USER_CANCELLATION`.
   - `onStopped()` never infers user cancellation, and `CancellationSignalRegistry.signalCancelled()` is documented and enforced as an in-memory execution-stop signal only.
3. **Resilient, idempotent cleanup without premature suppression**:
   - Replaced the single `cleanupExecuted` `AtomicBoolean` (which permanently suppressed recovery after any partial failure) with a `Mutex`-guarded per-step state machine (`quiescenceDone`, `httpShutdownDone`, `sinkClosedDone`, `engineDestroyedDone`, `cancelUnregisteredDone`, `activeUnregisteredDone`, `lockReleasedDone`, `poisonedDuringCleanup`, `cleanupCompleted`).
   - Added bounded `shutdownHttpClient()` and `flushAndCloseSink()` hooks to `ExecutionDelegate`.
   - Wrapped every cleanup step in `withTimeoutOrNull(quiescenceTimeoutMs)` + `try/catch` so one failure never skips subsequent safety handling.
   - Any quiescence, HTTP shutdown, sink close, or `FlutterEngine` destruction failure/timeout poisons the lock (`jobLockManager.markPoisoned`), preserves `.partial` data, keeps the worker live in `ActiveWorkerRegistry`, and **never** releases the lock.

> [!WARNING]
> **Tooling Verification Status**: Android/JVM tooling (`gradlew.bat`, `java`, `kotlinc`, `gradle`) is unavailable in this environment. **Kotlin compilation and Android execution are unverified.**

---

## 2. Lifecycle & State Transitions

```mermaid
stateDiagram-v2
    [*] --> PreLockCheck: execute(jobId, workerId)
    PreLockCheck --> Rejected: invalid jobId / poisoned / live worker
    PreLockCheck --> AcquiringLock: acquireJobAndPath(jobId)

    AcquiringLock --> Cleanup: PoisonedLockException / CancellationException
    AcquiringLock --> PostLockRevalidate: lock acquired

    PostLockRevalidate --> Cleanup: stopped / poisoned / live worker
    PostLockRevalidate --> Registered: tryRegister + cancelRegister

    Registered --> Cleanup: stoppedFlag set
    Registered --> Executing: delegate.runBody()

    Executing --> Cleanup: Success / Failure / Cancelled

    state Cleanup {
        [*] --> Quiescence
        Quiescence --> HttpShutdown: bounded awaitQuiescence
        HttpShutdown --> SinkClose: bounded shutdownHttpClient
        SinkClose --> EngineDestroy: bounded flushAndCloseSink
        EngineDestroy --> RegistryRemove: bounded destroyEngine
        RegistryRemove --> LockRelease: unregister(cancel, active)
        LockRelease --> [*]: release(lease) if all safe
    }

    Cleanup --> PoisonedHold: any resource teardown uncertain/failed
    Cleanup --> Completed: all steps succeeded & lock released
```

### Stop Classification Lattice

| `StopKind` | Trigger | Preserves `.partial` | Triggers Persistent User-Cancel |
| :--- | :--- | :--- | :--- |
| `NONE` | Default / normal completion | Yes | No |
| `WORKMANAGER_INTERRUPTION` | `onStopped()` with `isUserCancelled = false` | Yes | Never |
| `PROCESS_DEATH` | `markProcessDeath()` (process mismatch in Isar) | Yes | Never |
| `USER_CANCELLATION` | Explicit user-cancel path (`isUserCancelled = true`) | No (handled by Step 3.2+ user-cancel transition) | Yes |

- `stopKindRef.compareAndSet(StopKind.NONE, StopKind.WORKMANAGER_INTERRUPTION)` ensures a WorkManager interruption can never overwrite `USER_CANCELLATION` or `PROCESS_DEATH`.
- `FlacDownloadWorker.onStopped()` always passes `isUserCancelled = false`.

---

## 3. Exact Cleanup Failure & Timeout Behavior

All cleanup steps run inside `withContext(NonCancellable)` and `cleanupMutex.withLock`. Every resource step is bounded by `quiescenceTimeoutMs` (default `5_000L` ms).

| Step | Operation | Failure / Exception Behavior | Timeout Behavior | Lock & Registry Outcome | Retryable via `cleanupIdempotent()`? |
| :--- | :--- | :--- | :--- | :--- | :--- |
| 1 | Transfer quiescence (`awaitQuiescence`) | Caught; treated as `false` | Treated as `false` | `poisonedDuringCleanup = true`, `markPoisoned()`, preserves `.partial`, skips `ActiveWorkerRegistry.unregister` and `release(lease)` | `quiescenceDone = true` (already bounded & poisoned) |
| 2 | HTTP client shutdown (`shutdownHttpClient`) | Caught; treated as `false` | Treated as `false` | `poisonedDuringCleanup = true`, `markPoisoned()`, skips `ActiveWorkerRegistry.unregister` and `release(lease)` | Yes (`httpShutdownDone` stays `false`) |
| 3 | Sink flush & close (`flushAndCloseSink`) | Caught; treated as `false` | Treated as `false` | `poisonedDuringCleanup = true`, `markPoisoned()`, preserves `.partial`, skips `ActiveWorkerRegistry.unregister` and `release(lease)` | Yes (`sinkClosedDone` stays `false`) |
| 4 | `FlutterEngine` destruction (`destroyEngine`) | Caught; treated as `false` | Treated as `false` | `poisonedDuringCleanup = true`, `markPoisoned()`, skips `ActiveWorkerRegistry.unregister` and `release(lease)` | Yes (`engineDestroyedDone` stays `false`) |
| 5a | Cancel registry removal (`cancellationSignalRegistry.unregister`) | Caught; `cancelUnregisteredDone` stays `false` | N/A (in-memory) | Lock is **not** released (`safeToReleaseLock == false`) | Yes (`cancelUnregisteredDone` stays `false`) |
| 5b | Active worker registry removal (`activeWorkerRegistry.unregister`) | Caught; `activeUnregisteredDone` stays `false` | N/A (in-memory) | Lock is **not** released (`safeToReleaseLock == false`) | Yes (`activeUnregisteredDone` stays `false`) |
| 6 | Lock release (`jobLockManager.release`) | Caught; `lockReleasedDone` stays `false` | N/A (in-memory) | Only runs if `!poisonedDuringCleanup && !isPoisoned(jobId)` and steps 1–5 all succeeded | Yes (`lockReleasedDone` stays `false`) |

Once all steps 1–6 succeed, `cleanupCompleted.set(true)` is set, making all subsequent `cleanupIdempotent()` calls immediate no-ops.

---

## 4. Exact Code Changes

### `ActiveWorkerRegistry.kt`
- Marked class and `unregister()` as `open` for testability.
- Added private `lock = Any()` synchronizing `tryRegister`, `register`, `unregister`.
- Added `tryRegister(workerId, jobId, claimEpoch): ActiveWorkerHandle?` to atomically reject duplicate `workerId` or duplicate `jobId`.

### `CancellationSignalRegistry.kt`
- Marked class and `unregister()` as `open` for testability.
- Documented `signalCancelled()` as strictly an in-memory execution-stop signal.

### `FlacDownloadWorker.kt`
- Added `stoppedBeforeCoordinator = AtomicBoolean(false)` and checked `stoppedBeforeCoordinator.get() || isStopped` immediately after `FlacWorkerCoordinator` creation in `doWork()`.

### `FlacWorkerCoordinator.kt`
- Added `StopKind.PROCESS_DEATH`, `markProcessDeath()`, `isUserCancelled()`, `shouldPreservePartialData()`, and `AtomicReference<StopKind>` for race-safe monotonic transitions.
- Added `shutdownHttpClient()` and `flushAndCloseSink()` to `ExecutionDelegate` with default `true` implementations.
- Added post-lock revalidation (`stoppedFlag`, `isPoisoned`, `isLiveForJob`) and atomic `tryRegister()` in `execute()`.
- Replaced single `cleanupExecuted` `AtomicBoolean` with `cleanupMutex` + per-step completion flags and `cleanupCompleted` in `cleanupIdempotent()`.

### `JobLockManager.kt`, `JobFileExecutor.kt`, `LooperApplication.kt`
- Audited; no code changes required. `JobLockManager.release()` already refuses to unlock poisoned entries, `JobFileExecutor` already executes mutating file operations on `applicationScope` under `JobLockManager`, and `LooperApplication` provides the process-lifetime `processInstanceId` and registries.

---

## 5. Tests Added (`FlacWorkerCoordinatorTest.kt`)

| # | Test Method | Scenario Verified |
| :--- | :--- | :--- |
| 1 | `twoWorkersRacingPastPreLockChecksCannotBothRegisterOrExecute` | Atomic `tryRegister` rejection & mutex serialization (`maxConcurrent == 1`) |
| 2 | `poisonedStatusDiscoveredAfterLockAcquisitionIsRejectedWithoutRegistration` | Poisoning during lock wait results in `Failure` with no registration or execution |
| 3 | `stopDuringLockAcquisitionCancelsCleanlyWithoutStaleRegistryEntries` | `onStopped()` while waiting on lock returns `Cancelled` with clean registries and released lock |
| 4 | `userCancellationVsWorkManagerInterruptionPreservesClassificationAndResumableData` | Distinct `WORKMANAGER_INTERRUPTION`, `USER_CANCELLATION`, and `PROCESS_DEATH` states; no downgrade |
| 5 | `cleanupFailureDuringEngineDestructionPoisonsLockAndDoesNotReleaseOwnership` | `destroyEngine()` exception poisons lock, keeps lock held, keeps worker live |
| 6 | `cleanupFailureDuringRegistryRemovalDoesNotReleaseLockPrematurely` | `unregister()` exception prevents premature lock release |
| 7 | `repeatedCleanupAfterPartialCleanupFailureRecoversWithoutReRunningCompletedSteps` | Second `cleanupIdempotent()` skips already-destroyed engine, retries `unregister()`, and releases lock |
| 8 | `noPartialFileDeletionOnWorkManagerInterruption` | `.partial` file remains intact on `WORKMANAGER_INTERRUPTION` |
| 9 | `noLockReleaseWhenResourceQuiescenceIsUncertain` | Exception in `awaitQuiescence()` poisons lock, keeps lock held, and keeps worker live |

**Test Execution Status**: Not run (Kotlin compilation and Android execution are unverified because Android/JVM tooling is unavailable in this environment).

---

## 6. Unresolved Limitations & Scope Confirmation

- **Unresolved Limitations**:
  - Kotlin compilation and JUnit execution could not be run in this environment due to missing Android SDK / Gradle / JDK tooling.
  - A worker suspended inside `JobLockManager.acquireJobAndPath()` (`Mutex.lock()`) when another holder poisons the lock and intentionally never unlocks `jEntry.mutex` will remain suspended until cancelled (e.g., via WorkManager `onStopped()`).
- **Scope Restrictions Respected**:
  - No download execution implemented.
  - No `FlutterEngine` implementation added.
  - No retry scheduling added.
  - No changes to the existing YouTube Music downloader.
  - Step 2.1.4 Isar ownership contract preserved.
