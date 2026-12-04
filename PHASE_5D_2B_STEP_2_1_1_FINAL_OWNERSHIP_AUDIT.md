# PHASE 5D.2B STEP 2.1.1 — FINAL OWNERSHIP SAFETY AUDIT

**Repository:** `C:\Users\advai\.gemini\antigravity\scratch\Music-Research\Looper`  
**Milestone:** Step 2.1.1 Final Ownership Safety Audit (Before Step 3)  
**Inputs:** `PHASE_5D_2B_STEP_2_1_CORRECTIVE_AUDIT.md`, `lib/features/online/data/download_job_store.dart`, `lib/features/online/data/transfer_quiescence.dart`

---

## 1. Source Methods Inspected
- `lib/features/online/data/download_job_store.dart`: `scheduleRetryHandoff`, `recoverInterruptedJobs`, `completeLibraryReconciliation` (in both `IsarDownloadJobStore` and `InMemoryDownloadJobStore`).
- `lib/features/online/data/online_downloader.dart`: `_reconcileLibraryForJob`.
- `test/isar_download_job_store_test.dart`, `test/isar_ownership_and_reservation_test.dart`.

---

## 2. Issues Resolved & Exact Changes Made

### Issue 1 — Retry handoff must prove transfer quiescence
- **Defect:** `scheduleRetryHandoff` accepted a raw `bool sinkClosed` parameter, allowing a caller to pass `true` without proving stream cancellation, loop exit, flush, close, and `sink.done`.
- **Fix:**
  - Created `lib/features/online/data/transfer_quiescence.dart` containing `TransferQuiescenceSession`, `QuiescentSink`, `IoSinkQuiescentAdapter`, and `TransferQuiescenceProof` (private constructor `TransferQuiescenceProof._`, producible **only** by `TransferQuiescenceSession.quiesce()`).
  - `TransferQuiescenceSession.writeChunk()` throws `StateError` if called after quiescence starts or on a poisoned session.
  - `TransferQuiescenceSession.quiesce()` enforces the bounded 6-step sequence (`_closing = true` -> `subscription.cancel()` -> `httpClient.close(force: true)` -> `transferLoopDone` -> `sink.flush()` -> `sink.close()` -> `sink.done`). Any error or timeout marks `_poisoned = true` and returns `null`.
  - Updated `scheduleRetryHandoff` to require `TransferQuiescenceProof quiescence`, `expectedWorkerId`, and `expectedClaimEpoch`, rejecting any mismatch or unverified proof without clearing ownership or advancing `epoch`.

### Issue 2 — Malformed ownership recovery must be lock-protected
- **Defect:** `recoverInterruptedJobs` previously skipped `sameProcess` when `hasMalformedOwnership` was true (risking resetting a live worker's job) and did not acquire the per-job lock before repairing malformed ownership.
- **Fix:**
  - Added `JobLockTryAcquire? tryAcquireJobLock` and `JobLockRelease? releaseJobLock` to `recoverInterruptedJobs`.
  - For each candidate job, `recoverInterruptedJobs` acquires the per-job lock **before** entering `Isar.writeTxn` (skipping if contended) and releases it in `finally` after the transaction commits.
  - Inside `Isar.writeTxn`, `workerLiveInProcess` is evaluated **independently of `hasMalformedOwnership`**: if `isWorkerLive(activeWorkerId)` is `true` in the current process, the job is **never** reset to `queued`.

### Issue 3 — Completion must validate destination reservation ownership
- **Defect:** `completeLibraryReconciliation` only checked `existingRes.jobId == jobId` and could complete a job even if `DestinationReservation` had a mismatched `ownerWorkerId`, `ownerClaimEpoch`, or `canonicalDestKey`.
- **Fix:**
  - Inside `completeLibraryReconciliation` (`Isar.writeTxn`), before upserting `Song`, setting `completed`, or deleting `DestinationReservation`, it now validates:
    - `job.jobId == jobId`, `job.epoch == expectedEpoch`, `job.status != cancelled`, `expectedWorkerId`, `expectedClaimEpoch`.
    - When `canonicalDestKey != null` and `existingRes != null`: `existingRes.jobId == jobId`, `existingRes.canonicalDestKey == canonicalDestKey`, `existingRes.ownerWorkerId == expectedWorkerId`, and `existingRes.ownerClaimEpoch == expectedClaimEpoch`. Any mismatch aborts the entire transaction (`false`).

---

## 3. Verification Results
- **Android environment:** `java: missing`, `adb: missing`, `ANDROID_HOME=` -> Android compilation and device runtime tests remain **BLOCKED**.
- **`flutter analyze`:** **Passed** — `No issues found! (ran in 7.9s)`.
- **Targeted Stage 5 + Ownership/Reservation Tests (`flutter test test/isar_ownership_and_reservation_test.dart test/isar_download_job_store_test.dart test/download_job_store_test.dart test/retry_policy_and_scheduler_test.dart test/flac_verifier_test.dart`):** **58 passed, 0 failed** (including active stream + post-cancel write rejection, flush/close failures, stale quiescence/ownership rejection, lock-protected malformed ownership with live vs. dead worker, and reservation worker/claimEpoch/jobEpoch mismatch rejection).
- **Full `flutter test` suite:** **174 passed, 9 failed** — the exact same **9** pre-existing baseline `pumpAndSettle timed out` failures in `test/fluid_player_horizontal_swipe_test.dart` remain; zero new failures.

---

## 4. Remaining Limitations & Next Step
- Android Kotlin compilation and WorkManager 2.10.0 instrumented verification (Gates 1 & 2) remain blocked until JDK 17 + Android SDK + device/emulator are provisioned.
- **Stopped for review. Step 3 has not been started.**
