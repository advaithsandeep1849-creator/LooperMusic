# PHASE 5D.2B STEP 2.1.4 — MINIMAL RESERVATION OWNERSHIP CORRECTION

**Repository:** `C:\Users\advai\.gemini\antigravity\scratch\Music-Research\Looper`  
**Milestone:** Step 2.1.4 Minimal Reservation Ownership Correction (Before Step 3)  
**Modified Files:** `lib/features/online/data/download_job_store.dart`, `test/isar_ownership_and_reservation_test.dart`

---

## 1. Exact Correction (`completeLibraryReconciliation`)
Updated both `IsarDownloadJobStore.completeLibraryReconciliation` and `InMemoryDownloadJobStore.completeLibraryReconciliation` in `lib/features/online/data/download_job_store.dart`:

When `canonicalDestKey != null` (reservation-required path):
1. Reject immediately (`return false`) if `expectedWorkerId == null` or `expectedClaimEpoch == null`.
2. Inside the single `Isar.writeTxn` **before** any `Song` upsert, `DownloadJob` mutation, or `DestinationReservation` deletion:
   - Require `existingRes != null`.
   - Require `existingRes.jobId == jobId && existingRes.canonicalDestKey == canonicalDestKey`.
   - Require `existingRes.ownerWorkerId == expectedWorkerId` (rejects `null` stored `ownerWorkerId`).
   - Require `existingRes.ownerClaimEpoch == expectedClaimEpoch` (rejects `null` stored `ownerClaimEpoch`).
3. Removed the conditional `(existingRes.ownerWorkerId != null || expectedWorkerId != null)` guard so two `null`s can never match.
4. Preserved the explicit `canonicalDestKey == null && allowReservationFreeCompletion == true` desktop-only path.

---

## 2. Tests Added & Verification Results
Added real-Isar integration Test 18 (`test/isar_ownership_and_reservation_test.dart`) proving:
- Null `expectedWorkerId` is rejected.
- Null `expectedClaimEpoch` is rejected.
- Stored reservation with null `ownerWorkerId` is rejected.
- Stored reservation with null `ownerClaimEpoch` is rejected.
- On every rejection, `Song`, `DownloadJob.status` (`reconcilingLibrary`), and `DestinationReservation` remain unchanged.
- Restoring valid ownership completes `Song` upsert, `completed`, ownership clearing, and reservation deletion atomically.

### Verification Results
- **`flutter analyze`:** **Passed** — `No issues found! (ran in 15.2s)`.
- **Targeted Stage 5 + Ownership/Reservation/Quiescence Tests (`flutter test -j 1 test/isar_ownership_and_reservation_test.dart test/isar_download_job_store_test.dart test/download_job_store_test.dart test/retry_policy_and_scheduler_test.dart test/flac_verifier_test.dart`):** **64 passed, 0 failed**.

**Stopped for review. Step 3 has not been started.**
