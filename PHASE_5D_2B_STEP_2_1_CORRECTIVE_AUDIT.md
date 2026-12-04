# PHASE 5D.2B STEP 2.1 — OWNERSHIP AND RESERVATION CORRECTNESS AUDIT

**Repository:** `C:\Users\advai\.gemini\antigravity\scratch\Music-Research\Looper`  
**Milestone:** Step 2.1 Corrective Audit (Before Step 3)  
**Inputs:** `PHASE_5D_2B_STEP_2_REPORT.md`, `lib/features/library/domain/models/models.dart`, `lib/features/online/data/download_job_store.dart`, `lib/features/online/data/online_downloader.dart`

---

## 1. Source Files & Methods Inspected
- `lib/features/library/domain/models/models.dart`: `DownloadJob`, `DestinationReservation`.
- `lib/features/online/data/download_job_store.dart`: `IsarDownloadJobStore` and `InMemoryDownloadJobStore` (`claimForExecution`, `transitionState`, `scheduleRetryHandoff`, `markWorkManagerEnqueued`, `cancelJob`, `finalizeCancellationCleanup`, `reserveDestination`, `releaseDestinationReservation`, `recoverInterruptedJobs`, `cleanupOrphanPartials`).
- `lib/features/online/data/online_downloader.dart`: `_reconcileLibraryForJob`, `_upsertSongInIsar`.
- `test/isar_download_job_store_test.dart`, `test/isar_ownership_and_reservation_test.dart`.

---

## 2. Identified Defects & Exact Corrections

### Defect 1 — `releaseDestinationReservation` allowed omitting ownership identity
- **Issue:** `expectedWorkerId` was optional (`String?`) and `ownerClaimEpoch` was not persisted on `DestinationReservation`, allowing callers to omit ownership identity and release a worker-owned reservation, with no separate recovery path.
- **Correction:**
  - Added `int? ownerClaimEpoch;` to `@collection class DestinationReservation` in `models.dart` and regenerated `models.g.dart`.
  - `reserveDestination(...)` now records `ownerClaimEpoch = job.claimEpoch`.
  - `releaseDestinationReservation(...)` now **requires** `jobId`, `expectedWorkerId`, and `expectedClaimEpoch`, rejecting any mismatch against `DestinationReservation` or `DownloadJob`.
  - Added a separate explicit `releaseDestinationReservationForRecovery(...)` requiring `currentProcessInstanceId` and rejecting release while a live worker in the same process owns the job or while an un-reconciled destination file exists (`!allowDestExists`).

### Defect 2 — Reconciliation completion (`Song` upsert + `completed` + reservation release) was split across transactions
- **Issue:** `OnlineDownloader._reconcileLibraryForJob` executed `_performSongUpsert` and `transitionState(completed)` in two separate transactions and did not release `DestinationReservation`.
- **Correction:**
  - Added `completeLibraryReconciliation(...)` to `DownloadJobStore` (`IsarDownloadJobStore` and `InMemoryDownloadJobStore`), which atomically inside a **single `Isar.writeTxn`**:
    1. Validates `job.epoch == expectedEpoch`, `status != cancelled`, `expectedWorkerId`, and `expectedClaimEpoch`.
    2. Upserts `Song` (`songs.where().pathEqualTo(song.path).findFirst()` -> `songs.put(song)` + `syncCatalogInTxn()`).
    3. Transitions `job` to `completed`, clears `partialPath`, clears ownership (`activeWorkerId`, `activeProcessInstanceId`, `claimedAt`), and advances `epoch++`.
    4. Deletes the matching `DestinationReservation` (`canonicalDestKey` with `res.jobId == jobId`).
  - Updated `_reconcileLibraryForJob` in `online_downloader.dart` to call `completeLibraryReconciliation(...)` when `upsertSongOverride == null` (preserving the test override path for simulated DB failures).

### Defect 3 — `scheduleRetryHandoff` lacked a quiescence precondition
- **Issue:** `scheduleRetryHandoff` could clear ownership and advance `epoch` without confirming the HTTP stream terminated and `IOSink.close()` succeeded.
- **Correction:**
  - Added `required bool sinkClosed` and optional `int? expectedClaimEpoch` to `scheduleRetryHandoff`.
  - `scheduleRetryHandoff` immediately returns `false` if `!sinkClosed`, and rejects any job not in `downloading`/`verifying` or with mismatched `expectedEpoch`, `expectedWorkerId`, or `expectedClaimEpoch`.

### Defect 4 — Partial/malformed ownership fields were not rejected or repaired
- **Issue:** `claimForExecution` allowed `workerId != null` with `processInstanceId == null` (or vice-versa), and `recoverInterruptedJobs` did not detect partially populated ownership.
- **Correction:**
  - `claimForExecution` enforces all-or-nothing ownership (`(workerId == null) == (processInstanceId == null)`).
  - `recoverInterruptedJobs` detects malformed ownership (`(activeWorkerId == null) != (activeProcessInstanceId == null)` or `activeWorkerId != null && claimedAt == null`) and repairs it to `queued` with cleared ownership (`null`) and `epoch++`.

---

## 3. Added Tests & Actual Results
Added real-Isar integration tests in `test/isar_ownership_and_reservation_test.dart`:
- Test 9 (expanded): Wrong worker, wrong `claimEpoch`, and wrong `jobId` rejected on `releaseDestinationReservation`; authorized owner release and DB reopen verified.
- Test 10: `scheduleRetryHandoff` rejects `sinkClosed: false`, rejects stale worker, and succeeds when `sinkClosed: true`.
- Test 11: `completeLibraryReconciliation` rolls back `Song`, `completed`, and reservation atomically on simulated failure, and commits all 3 atomically on success.
- Test 12: `claimForExecution` rejects partial ownership, `recoverInterruptedJobs` repairs malformed ownership, and `releaseDestinationReservationForRecovery` enforces process-instance and disk-file guards.

### Verification Results
- **Android environment:** `java: missing`, `adb: missing`, `ANDROID_HOME=` -> Android Gradle compilation and device runtime tests remain **BLOCKED**.
- **`flutter analyze`:** **Passed** — `No issues found! (ran in 15.0s)`.
- **Targeted Stage 5 + Step 2.1 tests (`flutter test test/isar_ownership_and_reservation_test.dart test/isar_download_job_store_test.dart test/download_job_store_test.dart test/retry_policy_and_scheduler_test.dart test/flac_verifier_test.dart`):** **58 passed, 0 failed**.
- **Full `flutter test` suite:** **174 passed, 9 failed** — all 9 failures are the pre-existing `pumpAndSettle timed out` errors in `test/fluid_player_horizontal_swipe_test.dart`.

---

## 4. Remaining Limitations & Step 3 Recommendation
- **Remaining limitations:** Android Kotlin compilation and WorkManager 2.10.0 on-device instrumented verification (Gates 1 & 2) remain blocked until JDK 17 + Android SDK + device/emulator are provisioned.
- **Recommendation:** **Step 3 (WorkManager Worker & headless FlutterEngine) is safe to begin** once you review and approve Step 2.1.
