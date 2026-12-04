# PHASE 5D.2B STEP 2 REPORT — ISAR OWNERSHIP & ATOMIC STATE TRANSITIONS

**Repository:** `C:\Users\advai\.gemini\antigravity\scratch\Music-Research\Looper`  
**Step:** 2 of 6 (Isar Ownership & Atomic State Transitions Only)  
**Approved Design Reference:** `PHASE_5D_2A_13_2_FINAL_OWNERSHIP_CORRECTIONS.md`

---

## 1. Schema Changes (`lib/features/library/domain/models/models.dart` & `models.g.dart`)
- Added nullable/defaulted ownership & retry-handoff fields to `@collection class DownloadJob`:
  - `String? activeWorkerId;`
  - `String? activeProcessInstanceId;`
  - `DateTime? claimedAt;`
  - `int? claimEpoch;`
  - `int? cancelEpoch;`
  - `bool workManagerEnqueuePending = false;`
- Added `@collection class DestinationReservation`:
  - `@Index(unique: true) late String canonicalDestKey;`
  - `late String displayDestPath;`
  - `@Index() late String jobId;`
  - `String? ownerWorkerId;`
  - `String? ownerProcessInstanceId;`
  - `late String status;` (`'reserved'` | `'committed'`)
  - `late DateTime createdAt;` / `late DateTime updatedAt;`
- Registered `DestinationReservationSchema` in `lib/core/services/storage/db_service.dart` and regenerated `models.g.dart` via `dart run build_runner build --delete-conflicting-outputs`.

---

## 2. Exact Transaction Semantics & Ownership Rules (`lib/features/online/data/download_job_store.dart`)
- **`claimForExecution`:** Inside `Isar.writeTxn`, rejects poisoned jobs (`isPoisoned`), terminal jobs (`completed`, `failed`, `cancelled`), `reconcilingLibrary`, and future `retrying` deadlines. Reclaims interrupted `downloading`/`verifying` **only** when `oldProcessInstanceId != currentProcessInstanceId` (dead process) OR `sameProcess && isWorkerLive != null && !isWorkerLive(activeWorkerId)` (stopped worker). Atomically increments `epoch`, sets `claimEpoch`, `activeWorkerId`, `activeProcessInstanceId`, `claimedAt`, clears `nextRetryAt`, and increments `retryCount` only when claiming `retrying`.
- **`transitionState`:** Guarded by `expectedEpoch`, optional `expectedWorkerId` / `expectedClaimEpoch`, and `status != cancelled`. Supports `clearOwnership` and `workManagerEnqueuePending`. Retains ownership on `verifying -> reconcilingLibrary`.
- **`scheduleRetryHandoff` & `markWorkManagerEnqueued`:** Atomically sets `status = retrying`, `nextRetryAt`, `workManagerEnqueuePending = true`, clears ownership, and increments `epoch`. `markWorkManagerEnqueued` clears `workManagerEnqueuePending` only on matching `expectedEpoch`.
- **`cancelJob` & `finalizeCancellationCleanup`:** `cancelJob` is idempotent (repeated calls on `cancelled` return existing `epoch` without incrementing `epoch`). First cancel increments `epoch`, sets `cancelEpoch`, clears `workManagerEnqueuePending`, and **retains** `activeWorkerId` / `activeProcessInstanceId` / `claimedAt` when owned. `finalizeCancellationCleanup` enforces all 3 approved cases (live worker ack, unowned job, dead-process recovery).
- **`reserveDestination` & `releaseDestinationReservation`:** Atomically reserves `canonicalDestKey` (`DestinationReservation` unique index) and moves `DownloadJob` to `reconcilingLibrary` while retaining ownership. Release requires matching `jobId` (and `expectedWorkerId` when supplied).
- **Canonical helpers added:** `buildCanonicalJobId` (6-field SHA-256), `buildJobPartialPath` (64-char SHA-256), `buildCanonicalDestKey` (symlink-resolved parent + conservative lowercase basename).

---

## 3. State-Transition Summary
- `queued` / due `retrying` -> `downloading` (`claimEpoch = epoch++`, owner set)
- `downloading` -> `verifying` (owner retained, `epoch++`)
- `verifying` -> `reconcilingLibrary` (`DestinationReservation` created, owner retained, `epoch++`)
- `reconcilingLibrary` -> `completed` (`clearOwnership = true`, reservation released, `epoch++`)
- `downloading` -> `retrying` (`scheduleRetryHandoff`: owner cleared, `workManagerEnqueuePending = true`, `epoch++`)
- cancellable -> `cancelled` (`cancelJob`: `cancelEpoch = epoch++`, active owner retained; repeated `cancelJob` is no-op)
- `cancelled` -> cleanup complete (`finalizeCancellationCleanup`: owner & `partialPath` cleared, `epoch++`)

---

## 4. Tests & Verification Results
- **Environment check:** `java: missing`, `adb: missing`, `ANDROID_HOME=` -> Android Gradle compilation and device/emulator validation remain **BLOCKED**.
- **`flutter analyze`:** **Passed** — `No issues found! (ran in 10.6s)`.
- **Targeted Stage 5 + Step 2 Real-Isar Tests (`flutter test test/isar_ownership_and_reservation_test.dart test/isar_download_job_store_test.dart test/download_job_store_test.dart test/retry_policy_and_scheduler_test.dart test/flac_verifier_test.dart`):** **55 passed, 0 failed** (including 9 new real-Isar concurrency, cancellation, retry-handoff, destination-reservation, and DB-reopen tests in `test/isar_ownership_and_reservation_test.dart`).
- **Full `flutter test` suite:** **171 passed, 9 failed** — all 9 failures are the pre-existing `pumpAndSettle timed out` errors in `test/fluid_player_horizontal_swipe_test.dart`.
- **Migration status:** All new `DownloadJob` fields are nullable or defaulted (`false`), and `DestinationReservation` is an additive collection; DB close/reopen verified in `test/isar_ownership_and_reservation_test.dart`.

---

## 5. Remaining Risks & Next Step Readiness
- **Remaining risks:** Android compilation and instrumented runtime verification (Gates 1 & 2) remain blocked until JDK 17 + Android SDK + device/emulator are provisioned.
- **Step 3 readiness:** **Safe to begin** once Step 2 is reviewed and approved (no Worker or WorkManager scheduling was added in Step 2).
