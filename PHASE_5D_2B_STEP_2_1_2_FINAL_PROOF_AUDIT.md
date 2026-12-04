# PHASE 5D.2B STEP 2.1.2 — FINAL PROOF AND RECOVERY AUDIT

**Repository:** `C:\Users\advai\.gemini\antigravity\scratch\Music-Research\Looper`  
**Milestone:** Step 2.1.2 Final Proof and Recovery Audit (Before Step 3)  
**Inputs:** `PHASE_5D_2B_STEP_2_1_1_FINAL_OWNERSHIP_AUDIT.md`, `lib/features/online/data/transfer_quiescence.dart`, `lib/features/online/data/download_job_store.dart`, `lib/features/online/data/online_downloader.dart`

---

## 1. Source Methods Inspected & Changes Made

### 1. Bound & Single-Use `TransferQuiescenceProof` (`lib/features/online/data/transfer_quiescence.dart`, `download_job_store.dart`)
- Kept `TransferQuiescenceProof._(...)` private, bound to `(jobId, workerId, claimEpoch)` and producible **only** once by `TransferQuiescenceSession.quiesce()` (subsequent `quiesce()` calls return `null`).
- Added `_consumed` state (`isVerified => !_consumed`, `markConsumed()`).
- Inside `scheduleRetryHandoff(...)` (`IsarDownloadJobStore` and `InMemoryDownloadJobStore`):
  - Validates `quiescence.isVerified && quiescence.jobId == jobId && quiescence.workerId == expectedWorkerId && quiescence.claimEpoch == expectedClaimEpoch` before opening/committing the transaction.
  - Re-validates `job.jobId == jobId`, `job.epoch == expectedEpoch`, `job.status in {downloading, verifying}`, `job.activeWorkerId == expectedWorkerId`, and `job.claimEpoch == expectedClaimEpoch` inside `Isar.writeTxn`, then calls `quiescence.markConsumed()` upon commit so the proof cannot be reused.

### 2. Fail-Closed Recovery Locking (`download_job_store.dart`, `online_downloader.dart`)
- Updated `recoverInterruptedJobs(...)` with `bool allowUnlockedDesktopRecovery = false`.
- **Fail-closed guard:** If `tryAcquireJobLock == null || releaseJobLock == null` and `(currentProcessInstanceId != null || !allowUnlockedDesktopRecovery)`, `recoverInterruptedJobs` throws `ArgumentError` immediately without touching Isar.
- Lock acquisition runs **before** each job's `Isar.writeTxn`; `releaseJobLock` runs in `finally` **only if** `acquired == true` (an exception in `tryAcquireJobLock` never triggers `releaseJobLock`).
- Contended locks (`tryAcquireJobLock == false`) skip the job without mutating its state.
- Updated `OnlineDownloader._recoverPersistedLosslessJobsInternal()` to pass `allowUnlockedDesktopRecovery: !Platform.isAndroid` (preserving desktop execution while failing closed on Android without native lock callbacks).

### 3. Required Reservation Existence on Completion (`download_job_store.dart`, `online_downloader.dart`)
- Updated `completeLibraryReconciliation(...)` with `bool allowReservationFreeCompletion = false`:
  - If `canonicalDestKey != null`: a matching `DestinationReservation` **must** exist (`existingRes != null`) and pass `existingRes.jobId == jobId`, `existingRes.canonicalDestKey == canonicalDestKey`, `expectedWorkerId`, and `expectedClaimEpoch` before `Song` upsert, `completed` transition, or reservation deletion.
  - If `canonicalDestKey == null && !allowReservationFreeCompletion`: returns `false` (fails closed).
- Updated `OnlineDownloader._reconcileLibraryForJob()` to pass `canonicalDestKey` when a reservation exists, or `allowReservationFreeCompletion: !Platform.isAndroid` on desktop only.

---

## 2. Verification Results
- **`flutter analyze`:** **Passed** — `No issues found! (ran in 14.1s)`.
- **Targeted Stage 5 + Ownership/Reservation/Quiescence Tests (`flutter test test/isar_ownership_and_reservation_test.dart test/isar_download_job_store_test.dart test/download_job_store_test.dart test/retry_policy_and_scheduler_test.dart test/flac_verifier_test.dart`):** **61 passed, 0 failed** (including new tests 13–15 for `TransferQuiescenceProof` cross-job/worker/claimEpoch/reuse/stale-epoch rejection, fail-closed recovery locking & exception safety, and missing-reservation / mismatched-`destKey` completion rejection).
- **Broader `flutter test` observations:**
  - `test/home_skeletons_test.dart` + `test/queue_bottom_sheet_test.dart`: **7 passed, 2 failed** (unrelated UI layout/icon tests: `OfflineCardRowSkeleton` at line 44 and `QueueBottomSheet` at line 302).
  - Full `flutter test -j 2` excluding `fluid_player_horizontal_swipe_test.dart` reached `+165 -2` before timing out at `09:54` under parallel load on `retry_policy_and_scheduler_test.dart` (which passed in 5s when run in the targeted Stage 5 suite).
  - `test/fluid_player_horizontal_swipe_test.dart` continues to exhibit its pre-existing `pumpAndSettle timed out` failures (`+177 -8` observed before cancelling the full-suite run).

---

## 3. Remaining Limitations & Next Step
- **Android environment:** `java: missing`, `adb: missing`, `ANDROID_HOME=` -> Android Gradle compilation and WorkManager 2.10.0 on-device instrumented verification (Gates 1 & 2) remain **BLOCKED**.
- **Stopped for review. Step 3 has not been started.**
