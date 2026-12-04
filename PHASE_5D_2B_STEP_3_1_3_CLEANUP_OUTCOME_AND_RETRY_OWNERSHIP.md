# Stage 5D.2b — Step 3.1.3: Cleanup Outcome and Recovery Ownership

## 1. Summary

This step completes the Step 3.1 native worker lifecycle foundation by separating execution and cleanup outcomes, establishing a process-lifetime cleanup retry owner for safe bookkeeping retries, and enforcing `NonCancellable` internally inside `cleanupIdempotent()`.

> [!WARNING]
> **Tooling Verification Status**: `gradlew.bat` is missing and `java`, `kotlinc`, and `gradle` are unavailable in this environment. **Android/JVM compilation and test execution remain unverified.**

---

## 2. Exact Code Changes

### 1. Separated Execution & Cleanup Outcomes ([FlacWorkerCoordinator.kt](file:///C:/Users/advai/.gemini/antigravity/scratch/Music-Research/Looper/android/app/src/main/kotlin/com/looper/music/flac/FlacWorkerCoordinator.kt), [FlacDownloadWorker.kt](file:///C:/Users/advai/.gemini/antigravity/scratch/Music-Research/Looper/android/app/src/main/kotlin/com/looper/music/flac/FlacDownloadWorker.kt))
- Added `cause: Throwable? = null` to `ExecutionResult.Failure` to preserve original execution exceptions.
- Added `CleanupOutcome` (`Clean`, `RetryableFailure(failedStep, reason)`, `Poisoned(failedStep, reason)`) and `CoordinatorOutcome(executionResult, cleanupOutcome)`.
- Added `FlacWorkerCoordinator.executeDetailed(...) : CoordinatorOutcome` (with `execute(...)` delegating to `.executionResult` for existing callers) and `lastCleanupOutcome`.
- Updated `FlacDownloadWorker.doWork()` to call `executeDetailed()` and map the result via `FlacDownloadWorker.toWorkResult(outcome)`:
  - `CleanupOutcome.Poisoned`: returns `Result.failure(...)` with `KEY_CLEANUP_POISONED = true`, `KEY_CLEANUP_FAILED_STEP`, and `KEY_EXECUTION_RESULT`. **Never** returns `Result.success()` or `Result.retry()`.
  - `CleanupOutcome.RetryableFailure`: returns `Result.failure(...)` with `KEY_CLEANUP_RETRYABLE = true`, `KEY_CLEANUP_FAILED_STEP`, and `KEY_EXECUTION_RESULT`. **Never** returns `Result.success()`.
  - `CleanupOutcome.Clean`: maps `Success` -> `Result.success`, `Cancelled` -> `Result.success` (WorkManager ignores return values once stopped; preserves `.partial`), `Failure` -> `Result.failure`.

### 2. Process-Lifetime Cleanup Retry Owner ([CleanupRetryOwner.kt](file:///C:/Users/advai/.gemini/antigravity/scratch/Music-Research/Looper/android/app/src/main/kotlin/com/looper/music/flac/CleanupRetryOwner.kt), [LooperApplication.kt](file:///C:/Users/advai/.gemini/antigravity/scratch/Music-Research/Looper/android/app/src/main/kotlin/com/looper/music/LooperApplication.kt))
- Added `CleanupRetryOwner` on `LooperApplication.applicationScope` (`maxAttempts = 5`, exponential backoff `25ms`–`500ms`).
- **Lifetime & Shutdown Behavior**:
  - Lives for the OS process lifetime on `applicationScope`, surviving WorkManager worker coroutine cancellation.
  - Tracks active retry jobs by `"$jobId:$workerId"` in a `ConcurrentHashMap` to prevent duplicate retry loops.
  - Retains the original `FlacWorkerCoordinator`, worker identity, and `JobAndPathLease` (`storedLease`); never reacquires the job lock, never repeats `COMPLETED` destructive steps, never retries `Poisoned` cleanup, never unregisters another worker's entry, and never releases the lock while any registry entry or active resource remains.
  - Stops immediately on `CleanupOutcome.Clean` or `CleanupOutcome.Poisoned`.
  - If `maxAttempts` are exhausted, retains the held/active state until OS process restart.
  - `shutdown()` cancels all pending retry jobs and clears the active map.

### 3. Internal `NonCancellable` Enforcement ([FlacWorkerCoordinator.kt](file:///C:/Users/advai/.gemini/antigravity/scratch/Music-Research/Looper/android/app/src/main/kotlin/com/looper/music/flac/FlacWorkerCoordinator.kt))
- `cleanupIdempotent(...)` now executes its entire body (including acquiring and holding `cleanupMutex`) inside `withContext(NonCancellable)`, so callers cannot accidentally leave cleanup unprotected against coroutine cancellation.

---

## 3. Tests Added ([FlacWorkerCoordinatorTest.kt](file:///C:/Users/advai/.gemini/antigravity/scratch/Music-Research/Looper/android/app/src/test/kotlin/com/looper/music/flac/FlacWorkerCoordinatorTest.kt))

1. `successfulExecutionFollowedByFailedCleanupDoesNotProduceWorkManagerSuccess`
2. `failedEngineDestructionProducesDistinctCleanupFailureOutcome`
3. `retryableRegistryFailureIsAutomaticallyRetriedByCleanupRetryOwner`
4. `completedDestructiveStepsAreNotRepeatedDuringAutomaticRetry`
5. `poisonedCleanupIsNeverAutomaticallyRetried`
6. `cleanupRemainsProtectedFromCoroutineCancellationWhileWaitingForOrHoldingMutex`
7. `originalLockLeaseIsRetainedThroughBookkeepingRetries`
8. `noSecondWorkerCanAcquireJobWhileCleanupRetryIsPending`

---

## 4. Remaining Limitations & Scope Verification

- **Remaining Limitations**:
  - Android/JVM compilation and JUnit execution remain unverified due to missing `gradlew.bat`, `java`, `kotlinc`, and `gradle` in this environment.
  - If `CleanupRetryOwner` exhausts `maxAttempts` on a persistent in-memory registry failure, the job remains locked/live in-process until OS process restart (by design, to prevent unsafe lock release).
- **Scope Restrictions Respected**:
  - No download implementation, `FlutterEngine` initialization, or download retry scheduling added.
  - No changes to the YouTube Music downloader.
  - Step 2.1.4 Isar ownership contract preserved; Android execution remains single-process.
