# PHASE 5D.2A.13.2 — FINAL OWNERSHIP & PATH-SAFETY CORRECTIONS

**Repository:** `C:\Users\advai\.gemini\antigravity\scratch\Music-Research\Looper`  
**Milestone:** 5D.2a.13.2 (Design-Only Corrective Addendum — No Source, Schema, Gradle, Manifest, or Test Edits)  
**Corrects:** `PHASE_5D_2A_13_1_FINAL_CORRECTIONS.md`

---

## 1. Epoch-Safe Cancellation Acknowledgement

- **Native Registry Record (`CancellationSignalRegistry`):** Stores `{ jobId, workerId, claimEpoch, cancelEpoch? }`. When `cancelJob()` signals cancellation, `cancelEpoch` is recorded on the active entry.
- **Acknowledgement Payload:** `{ jobId: String, workerId: String, claimEpoch: int, cancelEpoch: int, sinkClosed: bool }`.
- **Validation Rules:** `acknowledgeQuiescence` accepts **only** if `(entry.jobId == jobId && entry.workerId == workerId && entry.claimEpoch == claimEpoch && entry.cancelEpoch == cancelEpoch && sinkClosed == true)`. Acknowledgements from stale `workerId`, stale `claimEpoch`, or stale `cancelEpoch` are rejected.
- **Idempotent Repeated Cancellation:** Calling `cancelJob()` when `job.status == cancelled` is a strict no-op returning the existing `cancelEpoch` without incrementing `epoch` or invalidating `W1`'s record.

---

## 2. Filesystem Path Identity (Conservative Collision Strategy)

Do not assume all Android shared storage is case-insensitive (ext4, f2fs, FUSE, exFAT/FAT32 SD cards differ). Separate:

1. **Lexical normalization:** Normalize `/` separators and collapse `.` / `..`.
2. **Existing parent-directory resolution:** Resolve symlinks on the existing parent directory (`Directory(parent).resolveSymbolicLinksSync()`) so `/sdcard/...` and `/storage/emulated/0/...` resolve identically.
3. **Display / move path (`DownloadJob.destinationPath`):** Exact `<resolvedParent>/<sanitizedFilename>.flac` passed to `Files.move` and stored in `Song.path`.
4. **Actual filesystem identity & conservative `DestinationReservation.canonicalDestKey`:**
   - Do **not** blindly rewrite filenames on disk. When exact case/Unicode equivalence of the underlying mount cannot be proven, use a **conservative collision key** (`canonicalDestKey = "${resolvedParent}/${nfcLower(filename)}"`) for `DestinationReservation` **plus** a case-insensitive/NFC basename check across `destDir.listSync()` under `destMutex`, backed by `Files.move` without `REPLACE_EXISTING`.
   - On case-insensitive mounts (FUSE/FAT32), this prevents `Track.flac` vs `track.flac` collisions; on case-sensitive mounts (ext4), a conservative collision simply triggers safe disambiguation (`<stem> (<id8>).flac`) with zero data loss.

---

## 3. Cancellation Cleanup Authorization (3 Independent Cases)

All three cases execute **under `jobMutex(jobId)` -> `pathMutex(canonPath)`** (Step 1 of lock ordering):

| Case | Actor | Exact Isar Authorization Predicate |
| :--- | :--- | :--- |
| **1. Live worker acknowledging own cancellation** | `W1` (after validated `acknowledgeQuiescence` with `sinkClosed == true`) | `job.status == cancelled && job.activeWorkerId == W1 && job.activeProcessInstanceId == currentProcessInstanceId && job.epoch == cancelEpoch` |
| **2. Cancellation before worker claim (unowned)** | UI / Recovery | `job.status == cancelled && job.activeWorkerId == null && job.activeProcessInstanceId == null && job.epoch == cancelEpoch` |
| **3. Recovery after owning process died** | Startup / Recovery in new process | `job.status == cancelled && job.activeWorkerId != null && job.activeProcessInstanceId != null && job.activeProcessInstanceId != currentProcessInstanceId && job.epoch == cancelEpoch` |

*(Case 3 proves the persisted owner belonged to a dead OS process instance before taking over `.partial` deletion and clearing ownership.)*

---

## 4. Complete Quiescence Timeout & Failure Matrix

Every quiescence step is bounded (`quiescenceStepTimeout = 5 s`):

| Step | On Timeout or Error | Lock Poisoned? | `.partial` Retained? | Cleanup / Delete Prohibited? |
| :--- | :--- | :--- | :--- | :--- |
| `streamSubscription.cancel()` | Uncancelled stream may still deliver `onData` | **Yes** | **Yes** | **Yes** |
| `_transferLoopDone.future` | Loop may still call `sink.add()` | **Yes** | **Yes** | **Yes** |
| `sink.flush()` | Buffered bytes / handle unconfirmed | **Yes** | **Yes** | **Yes** |
| `sink.close()` | OS file descriptor may still be open | **Yes** | **Yes** | **Yes** |
| `sink.done` | StreamConsumer teardown unconfirmed | **Yes** | **Yes** | **Yes** |

Only when **all 5 steps** complete normally (`sinkClosed == true`) is quiescence confirmed and deletion authorized. Poisoned locks clear **only** on actual OS process restart (`new processInstanceId`).

---

## 5. Preserved Android Verification Gates (From 5D.2a.13 / 13.1)

1. **Gate 1:** WorkManager `2.10.0` `APPEND_OR_REPLACE` delayed-successor `setInitialDelay` anchor (`BLOCKED -> ENQUEUED`) and early-wake (`now < nextRetryAt`) instrumented test.
2. **Gate 2:** Cross-engine Isar `watch()` delivery test (`FlacDownloadWorker` -> `MainActivity` `workManagerEnqueuePending = true`).

**Stopped for review. Ready to proceed to Stage 5D.2b implementation upon your approval.**
