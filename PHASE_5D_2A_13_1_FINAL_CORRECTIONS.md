# PHASE 5D.2A.13.1 — FINAL SPECIFICATION CORRECTIONS

**Repository:** `C:\Users\advai\.gemini\antigravity\scratch\Music-Research\Looper`  
**Milestone:** 5D.2a.13.1 (Design-Only Corrective Addendum — No Source, Schema, Gradle, Manifest, or Test Edits)  
**Corrects:** `PHASE_5D_2A_13_FINAL_IMPLEMENTATION_SPEC.md`

---

## 1. Corrected Dart `IOSink` Quiescence Sequence

In Dart, `IOSink.done` completes **only after `IOSink.close()` completes**; awaiting `sink.done` before `flush()`/`close()` would deadlock. The exact sequence is:

1. **Stop incoming stream events:** `await streamSubscription.cancel()` and `httpClient.close(force: true)` (per-job `HttpClient`), then await `_transferLoopDone.future` so no in-flight `onData` callback can call `sink.add()`.
2. **Prohibit further `sink.add()`:** Set `_sinkClosing = true` before flushing; every write path checks `if (_sinkClosing || cancelToken.isCancelled) return;`.
3. **Flush pending writes:** `await sink.flush()` (bounded by `sinkCloseTimeout`).
4. **Close sink:** `await sink.close()` (bounded by `sinkCloseTimeout`).
5. **Confirm `done`:** `await sink.done` (bounded by `sinkCloseTimeout`) to confirm the consumer closed with zero pending async errors.
6. **Error / timeout handling:** If any of steps (1)–(5) throws or exceeds `sinkCloseTimeout`, `quiescent = false` -> `JobLockManager.markPoisoned(jobId, canonPartial)`. **`.partial` deletion is strictly prohibited unless steps (1)–(5) all succeed (`sinkClosed == true`).**

---

## 2. Epoch-Safe Cancellation Acknowledgement

- **`claimEpoch`:** `DownloadJob.epoch` at the moment `claimForExecution` granted ownership to `activeWorkerId` (`W1`).
- **`cancelEpoch`:** `DownloadJob.epoch` committed by `cancelJob()` (`>= claimEpoch + 1`).
- **Acknowledgement Payload:** `{ jobId: String, workerId: String, claimEpoch: int, sinkClosed: bool }`.
- **Native Correlation:** `CancellationSignalRegistry` stores `(jobId, workerId, claimEpoch)` when `W1` starts. `acknowledgeQuiescence` succeeds **only if** `entry.jobId == jobId && entry.workerId == workerId && entry.claimEpoch == claimEpoch && sinkClosed == true`; stale `(workerId, claimEpoch)` payloads are rejected.
- **Isar Cleanup Commit:** `finalizeCancellationCleanup` commits in `Isar.writeTxn` **only if** `job.status == cancelled && job.activeWorkerId == W1 && job.activeProcessInstanceId == currentProcessInstanceId` (matching the retained owner regardless of whether `cancelJob` fired before or during `W1`'s unwind) and bumps `epoch++`.

---

## 3. Crash-Safe Destination Reservation Release

**Rule:** Never delete a `DestinationReservation` merely because `DownloadJob.status` becomes `failed`.

| Scenario | Reservation Rule |
| :--- | :--- |
| **Cancelled before rename** | No `DestinationReservation` was created (created only on `verifying -> reconciling_library`). |
| **Cancelled after entering `reconciling_library`** | Stage 5A.2: `cancelJob()` is a no-op; reservation remains until `completed`. |
| **Failed before rename** | No `DestinationReservation` exists. |
| **Failed / process death after rename, before `Song` upsert** | `DestinationReservation` **is retained**. Recovery inspects `destPath` under `destMutex`:<br>- **Valid `.flac`:** Upsert `Song` -> `completed` -> **then** delete `DestinationReservation`.<br>- **Corrupt `.flac`:** Verify `reservation.jobId == job.jobId`, remove corrupt `.flac` under `destMutex`, reset job to `queued`/`failed`, **then** delete `DestinationReservation`.<br>- **Missing `.flac`:** Reconcile `.partial` if present, or reset `queued` and delete `DestinationReservation` only after confirming `!File(destPath).existsSync()`. |

---

## 4. Canonical Destination Paths (Android)

1. Normalize separators (`/`) and collapse `.` / `..`.
2. Resolve symlinks on the **existing parent directory** (`Directory(parent).resolveSymbolicLinksSync()`), then join the **NFC-normalized** filename (since the target `.flac` file does not yet exist).
3. **Case sensitivity:** Android shared storage (`/storage/emulated/0/...`, FUSE/sdcardfs) is **case-insensitive**, whereas app-private storage (`/data/data/...`, ext4/f2fs) is **case-sensitive**.
   - `DestinationReservation.canonicalDestKey`: lowercase the resolved path when under case-insensitive shared storage (`/storage/emulated/`), preserving case on case-sensitive filesystems.
   - `DownloadJob.destinationPath`: stores the original-case resolved path for `Files.move`.

---

## 5. Normalized Ownership & Transition Terminology

All fields use consistent names: `activeWorkerId`, `activeProcessInstanceId`, `claimEpoch`, `cancelEpoch`, and `reconciliationOwnerId` (`W1` for worker-driven finalization, or `"recovery:<uuid>"` when recovery claims a dead owner's `reconciling_library` job).

| Operation | Native Locks Held | Isar Authorization Rule |
| :--- | :--- | :--- |
| **Download write** | `jobMutex` -> `pathMutex` | `status == downloading && activeWorkerId == W1 && activeProcessInstanceId == curId && epoch == claimEpoch` |
| **Cancellation delete** | `jobMutex` -> `pathMutex` | `quiescent == true && status == cancelled && activeWorkerId == actorId && (activeProcessInstanceId == curId \|\| oldId != curId)` |
| **Final rename (`Files.move`)** | `jobMutex` -> `pathMutex` -> `destMutex` | `status == reconciling_library && activeWorkerId == reconciliationOwnerId && reservation.jobId == jobId` |
| **Orphan cleanup** | `pathMutex(canonPath)` (`tryLock`) | Zero active/pending/poisoned `DownloadJob`s reference `canonPath` & `isSafePartialPath == true` |

---

## 6. Staged Android Verification Gates (Unverified Until Tested)

1. **Gate 1 — WorkManager 2.10.0 `APPEND_OR_REPLACE` Delayed-Successor Timing:**
   - *Exact test:* Instrumented test scheduling `W1` -> `retrying` -> `APPEND_OR_REPLACE` `W2(initialDelay = 10s)`, plus interrupting `W1` (`STOP_REASON_TIMEOUT` / constraint drop) before `Result.success()`. Measure whether `initialDelay` anchors at enqueue or `BLOCKED -> ENQUEUED`, and verify `now < nextRetryAt` early-wake yield.
   - *Blocks:* Stage 5D.2b completion until verified.
2. **Gate 2 — Cross-Engine Isar `watch()` Delivery on Android:**
   - *Exact test:* Headless `FlacDownloadWorker` engine writes `workManagerEnqueuePending = true` while foreground `MainActivity` engine is open; assert UI `watch()` fires and enqueues WorkManager (`KEEP`) without user interaction.
   - *Blocks:* Stage 5D.2b completion; if dual-engine `watch()` does not fire reliably on Android, add a lightweight Kotlin `WorkManagerReconciler` event broadcast alongside the persisted Isar flag.

**Stopped for review. No source code, schema, Gradle, manifest, or test files were modified.**
