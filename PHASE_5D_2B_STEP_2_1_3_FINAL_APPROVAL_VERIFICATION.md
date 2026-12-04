# PHASE 5D.2B STEP 2.1.3 — FINAL APPROVAL VERIFICATION

**Repository:** `C:\Users\advai\.gemini\antigravity\scratch\Music-Research\Looper`  
**Milestone:** Step 2.1.3 Final Approval Verification (Before Step 3)  
**Inputs:** `PHASE_5D_2B_STEP_2_1_2_FINAL_PROOF_AUDIT.md`, `lib/features/online/data/download_job_store.dart`, `lib/features/online/data/online_downloader.dart`

---

## A. Platform-Specific Recovery Policy

1. **Explicit Desktop-Platform Predicate (`lib/features/online/data/download_job_store.dart`):**
   - Added `DownloadJobStore.isDesktopOs({required bool isWindows, required bool isMacOS, required bool isLinux}) => isWindows || isMacOS || isLinux;` and `DownloadJobStore.isDesktopPlatform`.
   - Replaced `!Platform.isAndroid` in `OnlineDownloader._recoverPersistedLosslessJobsInternal()` and `OnlineDownloader._reconcileLibraryForJob()` with `DownloadJobStore.isDesktopPlatform`.
2. **Android & iOS Fail-Closed Confirmation:**
   - On Android and iOS, `DownloadJobStore.isDesktopPlatform` is `false`, so unlocked recovery and reservation-free completion are both disabled (`allowUnlockedDesktopRecovery: false`, `allowReservationFreeCompletion: false`).
   - `recoverInterruptedJobs` also throws `ArgumentError` whenever `currentProcessInstanceId != null` and lock callbacks (`tryAcquireJobLock`, `releaseJobLock`) are omitted — even if `allowUnlockedDesktopRecovery: true` were passed.
3. **Caller Audit of `recoverInterruptedJobs`:**
   - **Production caller:** `OnlineDownloader._recoverPersistedLosslessJobsInternal()` (`lib/features/online/data/online_downloader.dart:286`) — passes `allowUnlockedDesktopRecovery: DownloadJobStore.isDesktopPlatform`. *(Note: Native Android lock-callback wiring via `FlacRuntimeBridge` happens in Step 4/5 UI integration; until then Android fails closed with `ArgumentError` rather than running unlocked recovery.)*
   - **Test callers:** `test/download_job_store_test.dart` (lines 251, 329) and `test/isar_download_job_store_test.dart` (lines 646, 1360) explicitly pass `allowUnlockedDesktopRecovery: true` for desktop tests; `test/isar_ownership_and_reservation_test.dart` passes lock callbacks for Android/process-scoped tests.
4. **Tests Added (`test/isar_ownership_and_reservation_test.dart`, Test 16):**
   - Verified `isDesktopOs` returns `false` for Android/iOS and `true` for Windows/macOS/Linux.
   - Verified default `recoverInterruptedJobs()` and `recoverInterruptedJobs(currentProcessInstanceId: 'p2', allowUnlockedDesktopRecovery: true)` both throw `ArgumentError` when lock callbacks are omitted, while desktop-only `recoverInterruptedJobs(allowUnlockedDesktopRecovery: true)` succeeds.

---

## B. Reservation Ownership Checks

Inspected `IsarDownloadJobStore.completeLibraryReconciliation` and `InMemoryDownloadJobStore.completeLibraryReconciliation` (`lib/features/online/data/download_job_store.dart`):
- Inside the **same single `Isar.writeTxn`** and **before** any `Song` upsert, `DownloadJob` update, or `DestinationReservation` deletion, the code validates:
  1. `existingRes != null` (when `canonicalDestKey != null`).
  2. `existingRes.jobId == jobId`.
  3. `existingRes.canonicalDestKey == canonicalDestKey`.
  4. `(existingRes.ownerWorkerId != null || expectedWorkerId != null) => existingRes.ownerWorkerId == expectedWorkerId` (prevents omitting `expectedWorkerId` on a worker-owned reservation).
  5. `(existingRes.ownerClaimEpoch != null || expectedClaimEpoch != null) => existingRes.ownerClaimEpoch == expectedClaimEpoch` (prevents omitting `expectedClaimEpoch` on a worker-owned reservation).
- **Test Added (`test/isar_ownership_and_reservation_test.dart`, Test 17):**
  - Verified omitting `expectedWorkerId` or `expectedClaimEpoch`, mismatched `reservation.jobId`, mismatched `destKey`, wrong worker, and wrong `claimEpoch` are all rejected (`false`), and confirmed `Song`, `DownloadJob.status`, and `DestinationReservation` all remain unchanged until valid ownership is restored.

---

## C. Test-Suite Diagnosis & Exact Counts

1. **`flutter analyze`:** **Passed** — `No issues found! (ran in 14.4s)`.
2. **Targeted Stage 5 + Step 2.1.3 Suite (`flutter test test/isar_ownership_and_reservation_test.dart test/isar_download_job_store_test.dart test/download_job_store_test.dart test/retry_policy_and_scheduler_test.dart test/flac_verifier_test.dart`):**
   - **63 passed, 0 failed, 0 skipped** (ran in 6s).
3. **Individual UI Test Diagnosis (unmodified per `git status -s`):**
   - `test/home_skeletons_test.dart`: **3 passed, 1 failed, 0 skipped** (`OfflineCardRowSkeleton builds matching album card dimensions (120x120)` at line 44).
   - `test/queue_bottom_sheet_test.dart`: **4 passed, 1 failed, 0 skipped** (`QueueBottomSheet switches between Next and Related tabs and interacts with related songs` at line 302).
   - `test/fluid_player_horizontal_swipe_test.dart`: **6 passed, 7 failed (all 7 `pumpAndSettle timed out`), 0 skipped**.
   - **Baseline Evidence:** All 3 files have zero modifications in `git status -s`, and the exact `-9` failure count (`7 + 1 + 1 = 9`) was already present in the Step 1 baseline full-suite run (`task-1634`: `162 passed, 9 failed`), before any Dart or Isar changes were made.
4. **Full `flutter test` Suite (Single Run, `task-1991`, 94s):**
   - **173 passed, 9 failed, 0 skipped** (`7` `pumpAndSettle timed out` in `fluid_player_horizontal_swipe_test.dart`, `1` in `home_skeletons_test.dart`, `1` in `queue_bottom_sheet_test.dart`; `retry_policy_and_scheduler_test.dart` was aborted as `did not complete` when the runner exited at `01:34` due to those 9 failures, and passed `100%` in the targeted 6s run).

---

## D. Remaining Limitations & Next Step
- **Android tooling:** `java`, `adb`, and `ANDROID_HOME` remain unavailable on this host; Android compilation and instrumented tests remain **BLOCKED**.
- **Step 3 Status:** **Stopped for review. Step 3 has not been started.**
