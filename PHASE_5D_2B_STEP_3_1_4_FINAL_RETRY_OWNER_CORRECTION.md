# Stage 5D.2b — Step 3.1.4: Final Retry-Owner Concurrency Fix

## 1. Summary

This narrowly scoped correction resolves the remaining concurrency, identity-removal, and shutdown races in `CleanupRetryOwner.kt`, adds deterministic concurrency tests in `FlacWorkerCoordinatorTest.kt`, and completes independent concurrency and test reviews to close Step 3.1.

---

## 2. Concurrency & Shutdown Fixes (`CleanupRetryOwner.kt`)

1. **Atomic Retry Registration**:
   - `enqueue()` now creates a lazy coroutine (`CoroutineStart.LAZY`) before acquiring `lock`.
   - Under `synchronized(lock)`, it checks `closed`, then atomically inserts via `activeRetries.putIfAbsent(retryKey, job)` (or replaces a non-active completed/cancelled entry via `replace(retryKey, existing, job) || putIfAbsent(retryKey, job) == null`).
   - `job.start()` is called only after winning registration; losing or post-shutdown lazy jobs are immediately discarded via `job.cancel()` without ever running.
2. **Identity-Safe Removal**:
   - Replaced unconditional `activeRetries.remove(retryKey)` in `finally` with `activeRetries.remove(retryKey, job)`, ensuring an older exiting loop can never remove a newer `Job` registration.
3. **Mutually Safe Shutdown**:
   - `shutdown()` acquires `lock`, sets `closed = true`, snapshots `activeRetries.values.toList()`, and clears `activeRetries` atomically before cancelling all snapshotted jobs.
   - No retry can register after `closed == true`, and no started retry can miss `shutdown()`'s cancellation snapshot.
   - Held leases and poisoned locks remain untouched.

---

## 3. Command Centre & Skills Used

- **Command Centre**: `C:\Users\advai\.gemini\antigravity\scratch\antigravity-command-centre\command-centre.mjs`
- **Registry Inspected**: `C:\Users\advai\.gemini\antigravity\scratch\youtube-learning-intelligence\SKILLS_REGISTRY.json`
- **Unavailable Skill Categories**: No dedicated Kotlin concurrency, Android WorkManager, or Kotlin/JVM JUnit testing skills exist in `SKILLS_REGISTRY.json` (`unit-tests` is `Blocked by dependency` and targets `bun test`). Standard Kotlin concurrency and WorkManager engineering practices were applied for those domains.
- **Skills Routed & Roles**:
  - **Implementation Owner** (main agent): Narrowly scoped fix in `CleanupRetryOwner.kt` and deterministic tests in `FlacWorkerCoordinatorTest.kt`.
  - **Independent Concurrency Reviewer** (`research` subagent, `code-review-and-quality`): Audited atomic registration, identity-safe removal, shutdown mutual exclusion, and lease/poison preservation. Identified one minor `putIfAbsent`/`replace` race on externally cancelled entries, which was fixed.
  - **Independent Test Reviewer** (`research` subagent, `debugging-and-error-recovery` + `code-review-and-quality`): Verified deterministic `CompletableDeferred` synchronization and absence of `delay`-based flakiness across all 4 new tests. Identified unused setup variables in `concurrentEnqueueCallsForSameKeyCreateExactlyOneRetryLoop`, which were cleaned up.

---

## 4. Exact Files Changed

- [CleanupRetryOwner.kt](file:///C:/Users/advai/.gemini/antigravity/scratch/Music-Research/Looper/android/app/src/main/kotlin/com/looper/music/flac/CleanupRetryOwner.kt)
- [FlacWorkerCoordinatorTest.kt](file:///C:/Users/advai/.gemini/antigravity/scratch/Music-Research/Looper/android/app/src/test/kotlin/com/looper/music/flac/FlacWorkerCoordinatorTest.kt)
- [PHASE_5D_2B_STEP_3_1_4_FINAL_RETRY_OWNER_CORRECTION.md](file:///C:/Users/advai/.gemini/antigravity/scratch/Music-Research/Looper/PHASE_5D_2B_STEP_3_1_4_FINAL_RETRY_OWNER_CORRECTION.md)

---

## 5. Exact Tests Executed and Results

### Executed Checks
- `flutter analyze` (in `Looper`): **Passed** — `No issues found! (ran in 8.4s)`.

### Blocked / Unavailable Checks
- `flutter test test/download_job_store_test.dart test/isar_ownership_and_reservation_test.dart`: **Blocked by host policy** — `flutter_tester.exe` failed to launch due to Windows Application Control / Smart App Control policy (WDAC).
- Kotlin/JVM compilation and JUnit tests (`FlacWorkerCoordinatorTest.kt`, including the 4 new deterministic concurrency tests `concurrentEnqueueCallsForSameKeyCreateExactlyOneRetryLoop`, `differentJobKeysRetryIndependently`, `olderCompletedJobCannotRemoveNewerRegistration`, and `shutdownRacingWithEnqueueLeavesNoUntrackedRetryJob`, plus all existing Step 3.1.1–3.1.3 tests): **Unverified** — `gradlew.bat` is missing and `java`, `kotlinc`, and `gradle` are unavailable in this environment.

---

## 6. Remaining Known Limitations

1. **Android/JVM Compilation & Execution Gate**: Kotlin compilation and JUnit execution could not be run in this environment due to missing Android/JVM tooling; this remains a separate release gate before shipping Step 3.x to Android.
2. **Flutter Test Runner Host Policy**: `flutter_tester.exe` is blocked by Windows Application Control (WDAC) on this machine.
3. **Exhausted Bookkeeping Retries**: If `CleanupRetryOwner` exhausts `maxAttempts` on a persistent in-memory registry failure, the job remains locked/live until OS process restart (by design, to prevent unsafe lock release).

---

## 7. Step 3.1 Final Approval Status

**Yes — Step 3.1 is ready for final approval (with Android compilation/execution recorded as a separate release gate).** The source audit, independent concurrency review, and independent test review all pass with no remaining safety defects, and Step 3.1 is ready to close so work can proceed to Step 3.2.
