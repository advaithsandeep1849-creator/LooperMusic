# Stage 5D.2b — Step 3.1.2: Cleanup Dependency and Lifecycle Correction

## 1. Summary of Corrections

This step corrects the remaining resource-lifecycle and cleanup-dependency issues in `FlacWorkerCoordinator.kt` and `FlacDownloadWorker.kt` without advancing into Step 3.2.

### Key Corrections
1. **Strict Cleanup Dependency Chain**: `FlacWorkerCoordinator.cleanupIdempotent()` now enforces the strict sequential dependency order:
   1. Transfer quiescence (`awaitQuiescence`)
   2. HTTP client shutdown (`shutdownHttpClient`)
   3. Sink flush and close (`flushAndCloseSink`)
   4. `FlutterEngine` destruction (`destroyEngine`)
   5. Cancellation registry removal (`cancellationSignalRegistry.unregister`)
   6. Active worker registry removal (`activeWorkerRegistry.unregister`)
   7. Native lock release (`jobLockManager.release`)
   - Any failure or timeout in steps 1–4 immediately marks that step `CleanupStepState.PERMANENTLY_POISONED`, poisons the job lock (`jobLockManager.markPoisoned`), preserves `.partial` data, retains the active worker registration and native lock, and **returns immediately** without executing any dependent teardown steps.
2. **Explicit Retry Semantics**: Added `CleanupStepState` (`PENDING`, `COMPLETED`, `RETRYABLE_FAILED`, `PERMANENTLY_POISONED`) to prevent repeating destructive operations or releasing locks prematurely.
3. **Process-Death & Cancellation Semantics**: Clarified in code KDoc and tests that abrupt OS process termination is detected by the *next* OS process using its fresh `processInstanceId` and the Step 2.1.4 Isar recovery protocol (never via `onStopped()` or a synthetic callback), and that WorkManager interruption remains strictly separate from persistent user cancellation.

> [!WARNING]
> **Tooling Verification Status**: `gradlew.bat` is missing and `java`, `kotlinc`, and `gradle` are unavailable in this environment. **Kotlin compilation and Android execution remain unverified.**

---

## 2. Cleanup Dependency & Retry Classification

```mermaid
flowchart TD
    S1["1. Transfer Quiescence"] -->|COMPLETED| S2["2. HTTP Client Shutdown"]
    S1 -->|Fail / Timeout| P1["PERMANENTLY_POISONED: markPoisoned, retain registry & lock, STOP"]

    S2 -->|COMPLETED| S3["3. Sink Flush & Close"]
    S2 -->|Fail / Timeout| P2["PERMANENTLY_POISONED: markPoisoned, retain registry & lock, STOP"]

    S3 -->|COMPLETED| S4["4. FlutterEngine Destruction"]
    S3 -->|Fail / Timeout| P3["PERMANENTLY_POISONED: markPoisoned, retain registry & lock, STOP"]

    S4 -->|COMPLETED| S5["5. Cancellation Registry Removal"]
    S4 -->|Fail / Timeout| P4["PERMANENTLY_POISONED: markPoisoned, retain registry & lock, STOP"]

    S5 -->|COMPLETED| S6["6. Active Worker Registry Removal"]
    S5 -->|Exception| R5["RETRYABLE_FAILED: retain lock, return"]

    S6 -->|COMPLETED| S7["7. Native Lock Release"]
    S6 -->|Exception| R6["RETRYABLE_FAILED: retain lock, return"]

    S7 -->|COMPLETED| DONE["cleanupCompleted = true"]
    S7 -->|Exception| R7["RETRYABLE_FAILED: return"]
```

### Per-Step Retry Classification Table

| Step | Operation | On Success | On Failure / Timeout | Same-Process Retryable? |
| :--- | :--- | :--- | :--- | :--- |
| 1 | Transfer quiescence | `COMPLETED` (skipped on retry) | `PERMANENTLY_POISONED` until process restart | **No** — never retries destructive teardown when quiescence is uncertain |
| 2 | HTTP client shutdown | `COMPLETED` (skipped on retry) | `PERMANENTLY_POISONED` until process restart | **No** — aborts dependent sink/engine teardown |
| 3 | Sink flush and close | `COMPLETED` (skipped on retry) | `PERMANENTLY_POISONED` until process restart | **No** — never destroys `FlutterEngine` under an unclosed sink |
| 4 | `FlutterEngine` destruction | `COMPLETED` (skipped on retry) | `PERMANENTLY_POISONED` until process restart | **No** — retains `ActiveWorkerRegistry` and lock |
| 5 | Cancellation registry removal | `COMPLETED` (skipped on retry) | `RETRYABLE_FAILED` (stops before step 6) | **Yes** — safely retryable once steps 1–4 are `COMPLETED` |
| 6 | Active worker registry removal | `COMPLETED` (skipped on retry) | `RETRYABLE_FAILED` (stops before step 7) | **Yes** — safely retryable once steps 1–5 are `COMPLETED` |
| 7 | Native lock release | `COMPLETED` (skipped on retry) | `RETRYABLE_FAILED` (unless poisoned) | **Yes** — safely retryable; never runs if poisoned |

Repeated calls to `cleanupIdempotent()` are guaranteed not to:
- Destroy an engine twice (`engineDestroyState == COMPLETED` skips step 4; `PERMANENTLY_POISONED` in steps 1–3 aborts before step 4).
- Close an already-closed sink unsafely (`sinkCloseState == COMPLETED` skips step 3).
- Release a lock twice (`lockReleaseState == COMPLETED` and `cleanupCompleted` skip step 7).
- Unregister another worker's registry entry (`activeUnregisterState == COMPLETED` skips step 6, and `storedActiveRegistered` / `registered` only track this coordinator's own registration).
- Accidentally clear a poisoned lock (`!poisonedDuringCleanup && !jobLockManager.isPoisoned(jobId)` plus `JobLockManager.release()`'s internal poison guard).

---

## 3. Process-Death & Cancellation Semantics

- **Process death**: `FlacWorkerCoordinator.markProcessDeath()` is **not** expected to run after abrupt OS process termination (since the terminated process cannot execute callbacks). The next application process detects stale ownership by comparing its new `LooperApplication.processInstanceId` against Isar's persisted owner process ID under the Step 2.1.4 Isar recovery protocol. `onStopped()` does not detect process death, and no synthetic process-death callback was added.
- **Cancellation**: `FlacDownloadWorker.onStopped()` always passes `isUserCancelled = false`, keeping WorkManager interruption (`StopKind.WORKMANAGER_INTERRUPTION`) strictly separate from persistent user cancellation (`StopKind.USER_CANCELLATION`). The explicit user-cancellation bridge and Isar cancellation transition will be integrated in a later step (Steps 3.2/3.3).

---

## 4. Files Modified

- [FlacWorkerCoordinator.kt](file:///C:/Users/advai/.gemini/antigravity/scratch/Music-Research/Looper/android/app/src/main/kotlin/com/looper/music/flac/FlacWorkerCoordinator.kt)
- [FlacDownloadWorker.kt](file:///C:/Users/advai/.gemini/antigravity/scratch/Music-Research/Looper/android/app/src/main/kotlin/com/looper/music/flac/FlacDownloadWorker.kt)
- [FlacWorkerCoordinatorTest.kt](file:///C:/Users/advai/.gemini/antigravity/scratch/Music-Research/Looper/android/app/src/test/kotlin/com/looper/music/flac/FlacWorkerCoordinatorTest.kt)

---

## 5. Step 3.1.2 Tests Added (`FlacWorkerCoordinatorTest.kt`)

1. `failedTransferQuiescencePreventsHttpSinkAndEngineTeardown`
2. `failedHttpShutdownPreventsDependentTeardown`
3. `failedSinkClosurePreventsEngineDestruction`
4. `failedEngineDestructionRetainsWorkerRegistrationAndLock`
5. `successfulCleanupPerformsOperationsInExactDependencyOrder`
6. `repeatedCleanupDoesNotRepeatCompletedDestructiveOperations`
7. `poisonedCleanupCannotReleaseItsLockEvenOnRepeatedCalls`
8. `processDeathRecoveryIsNotDependentOnOnStopped`

**Test Execution**: Not run (`gradlew.bat` missing; `java`, `kotlinc`, `gradle` unavailable). Kotlin compilation and Android execution remain unverified.

---

## 6. Scope Restrictions Verified

- Step 2.1.4 Isar ownership contract unchanged.
- Existing YouTube Music downloader untouched.
- No download execution, `FlutterEngine` initialization, or retry scheduling implemented.
