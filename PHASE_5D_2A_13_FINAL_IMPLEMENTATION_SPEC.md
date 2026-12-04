# PHASE 5D.2A.13 — FINAL CONCURRENCY CLOSURE & IMPLEMENTATION SPECIFICATION

**Repository:** `C:\Users\advai\.gemini\antigravity\scratch\Music-Research\Looper`  
**Milestone:** 5D.2a.13 (Design Audit Only — No Source Code, Schema, Gradle, Manifest, or Test Edits)  
**Target Runtime:** AndroidX WorkManager `2.10.0` (`android/app/build.gradle.kts`), Isar, Flutter/Dart  
**Status:** Consolidated Implementation-Ready Specification (Pending Review)

---

## 1. Decisions & Corrections from Stage 5D.2a.12

1. **Linearizable Cancellation vs. Rename:** `verifying -> reconciling_library` commits inside `Isar.writeTxn` under `jobMutex -> pathMutex -> destMutex`. Because `Isar.writeTxn` serializes `cancelJob()` and `verifying -> reconciling_library`, and `reconciling_library` is non-cancellable (Stage 5A.2), `cancelJob()` either commits *before* `reconciling_library` (aborting `W1` before `Files.move`) or is a no-op *after* `reconciling_library` commits.
2. **Correlated Quiescence Ack:** `MethodChannel` push is never treated as proof of quiescence. Kotlin awaits a correlated `(jobId, workerId, epoch)` quiescence acknowledgement after `sink.close()` returns normally; otherwise the lock is poisoned.
3. **Deadlock-Safe Destination Fallback:** A worker holds **at most one `destMutex`** at a time, releasing an occupied `destMutex(dest_k)` before acquiring `destMutex(dest_{k+1})`.
4. **Complete Canonical Job Identity:** Includes `providerId`, `serverId`, `sourceTrackId`, `outputFormat`, `qualityPreference`, and `destinationRootId`, serialized unambiguously via canonical JSON array before SHA-256 hashing (cryptographically negligible collision risk, backed by Isar unique indexes).
5. **No-Overwrite vs. Atomicity:** `Files.move(src, dst)` without `REPLACE_EXISTING` enforces no-overwrite (`FileAlreadyExistsException`) on Android API 29+, while atomicity across FUSE/scoped storage is distinguished from no-overwrite semantics.
6. **Per-Job `HttpClient`:** Each `FlacDownloadWorker` transfer creates and closes its own `HttpClient` (`close(force: true)` on cancel) so aborting one job never affects concurrent jobs.

---

## 2. Consolidated Stage 5D Android Execution Specification

### A. Ownership, Process Identity & Lock Ordering
- **`processInstanceId`:** Generated once in `LooperApplication.onCreate()` (`UUID.randomUUID().toString()`), shared by `MainActivity`, `FlacDownloadWorker`, `JobLockManager`, `JobFileExecutor`, and `CancellationSignalRegistry` in the single `com.looper.music` OS process.
- **`ActiveWorkerRegistry`:** Tracks live `(workerId, jobId, isStopping)` in `LooperApplication`. Registered on `doWork()` entry; unregistered in `finally` **only after** HTTP abort, `sink.close()`, Isar release, and `FlutterEngine.destroy()`.
- **Global Lock Order (`JobLockManager`, `kotlinx.coroutines.sync.Mutex`):**
  1. `jobMutex(jobId)`
  2. `pathMutex(canonicalPartialPath)`
  3. `destMutex(canonicalDestPath)` *(at most one `destMutex` held at a time; release `dest_k` before acquiring `dest_{k+1}`)*
  *(Released in reverse order; workers use suspending `lock()`, UI recovery/orphan cleanup use non-blocking `tryLock()`.)*
- **6-Step Operation Order:** (1) Acquire native lock(s) -> (2) Atomic Isar auth check -> (3) Confirm `(status, activeWorkerId, activeProcessInstanceId, epoch, !isPoisoned)` -> (4) Filesystem op outside Isar txn -> (5) Revalidate & commit in `Isar.writeTxn` -> (6) Release native lock(s).

### B. Concrete Cancellation Bridge & Quiescence
1. **Register:** Kotlin registers `CancellationSignalRegistry[jobId:workerId] = AtomicBoolean(false)`. Dart registers `CancellationToken`.
2. **Signal:** `FlacDownloadWorker.onStopped()` sets `AtomicBoolean(true)` **synchronously** and fires a non-blocking `MethodChannel` `"cancelTransfer"` push. `cancelJob()` commits `status = cancelled`, `cancelEpoch = E + 1` (retaining `activeWorkerId = W1` if owned) and calls `WorkManager.cancelUniqueWork("flac:$jobId")`.
3. **Check & Drain:** Dart's single-writer sequential loop checks `cancelToken.isCancelled` (local flag + native registry) before each `sink.add(chunk)`. On cancel: `await streamSub.cancel()`, `httpClient.close(force: true)` (per-job client), `await sink.done`, `await sink.flush()`, `await sink.close()` (bounded by `sinkCloseTimeout`).
4. **Acknowledge:** Only after `sink.close()` returns normally does Dart send `acknowledgeQuiescence(jobId, workerId, epoch, sinkClosed: true)`.
5. **Failure / Poisoned Lock:** If `FlutterEngine` is destroyed, Dart is unresponsive, or `sink.close()` throws/times out, `JobLockManager.markPoisoned(jobId, canonPartial)` keeps `jobMutex` & `pathMutex` locked for the OS process lifetime, blocks retries in `claimForExecution`, and surfaces: *"Download file handle is stuck. Open Android Settings -> Apps -> Looper -> Force Stop, then reopen Looper to recover."* Unrelated jobs (`jobB`) are unaffected.

### C. Canonical Job Identity & Path Exclusivity
- **Canonical Input:** `jsonEncode([providerId, serverId, sourceTrackId, outputFormat, qualityPreference, destinationRootId])`.
- **`jobId`:** `sha256Hex(canonicalInput)` (with `@Index(unique: true)` in Isar).
- **Partial Path:** `<downloadDir>/.looper_part_${sha256Hex(canonicalInput)}.partial` (legacy `.flac.partial` rows keep their persisted `partialPath` until completion/cancel).
- **Orphan Cleanup:** Acquires `tryLock(pathMutex(canonPath))`, validates `isSafePartialPath(path, dir)`, and deletes via `JobFileExecutor` only if zero non-terminal/owned/poisoned `DownloadJob`s reference `canonPath`.

### D. Destination Reservation & Finalization
- **`DestinationReservation` (`@Index(unique: true) canonicalDestPath`):**
  1. Under `jobMutex -> pathMutex -> destMutex(dest_k)`, check `DestinationReservation`, `Song`, and disk. If occupied by a different recording, **unlock `destMutex(dest_k)`**, pick `dest_{k+1}` (`<stem> (${jobId.substring(0,8)}_${k}).flac`), and lock `destMutex(dest_{k+1})`.
  2. In `Isar.writeTxn`, insert `DestinationReservation(dest_k, jobId, reserved)` and transition `verifying -> reconciling_library` (`destinationPath = dest_k`, retaining `W1`, `epoch++`).
  3. Outside Isar txn, run `Files.move(partial, dest_k)` without `REPLACE_EXISTING` (no-overwrite guaranteed via `FileAlreadyExistsException`; atomic on POSIX same-FS, though FUSE storage on Android requires Stage 5A.2 post-crash recovery if interrupted).
  4. In `Isar.writeTxn`, revalidate `(W1, reconciling_library)`, upsert `Song`, set `DownloadJob.status = completed` (`partialPath = null`, ownership `null`, `epoch++`), and delete `DestinationReservation`.
- **Stale/Cancelled Reservations:** Deleted on `cancelJob` cleanup, `failed` transition, or dead-owner startup recovery.

### E. WorkManager 2.10.0, Executor Isolation & Retries
- **Android Executor Isolation:** Desktop (`!Platform.isAndroid`) unchanged. On Android, `_queue`, `_pumpQueue()`, and `_retryTimers` are disabled for FLAC jobs; `FlacDownloadWorker` is the sole executor and processes only `inputData.jobId`.
- **Rescheduling Authority:** WorkManager auto-reschedules `STOP_REASON_CONSTRAINT_*` / `STOP_REASON_TIMEOUT` (`ENQUEUED` — zero manual enqueue in `onStopped()`). App code enqueues `APPEND_OR_REPLACE` pre-return for `retrying` (`nextRetryAt` authoritative) and `KEEP` in UI Isar watcher (`workManagerEnqueuePending == true`) / startup recovery.
- **`verifying` Recovery:** Returns `verifying -> queued` and re-enters Stage 5B (`Range` + `If-Range` -> `416` + `FlacVerifier`), avoiding full retransmission while validating server `ETag`/`Last-Modified`.

---

## 3. Canonical State-Transition Table

| Transition | Prior Status | Expected Owner | Expected `epoch` | New Status | New Owner | New `epoch` | Native Locks |
| :--- | :--- | :--- | :--- | :--- | :--- | :--- | :--- |
| Claim | `queued` / due `retrying` | `null` | `E` | `downloading` (`retryCount++` if retry) | `W1`, `curId` | `E + 1` | `job` -> `path` |
| Verify | `downloading` | `W1`, `curId` | `E` | `verifying` | `W1`, `curId` | `E + 1` | `job` -> `path` |
| Reserve & Reconcile | `verifying` | `W1`, `curId` | `E` | `reconciling_library` (`DestinationReservation`) | `W1`, `curId` | `E + 1` | `job` -> `path` -> `dest` |
| Complete | `reconciling_library` | `W1` / `recToken` | `E` | `completed` (delete `DestinationReservation`) | `null` | `E + 1` | `job` -> `path` -> `dest` |
| Transient Retry | `downloading` | `W1`, `curId` | `E` | `retrying` (`nextRetryAt`, `enqueuePending=true`) | `null` | `E + 1` | `job` -> `path` |
| Clean Preempt | `downloading` | `W1`, `curId` | `E` | `queued` (reconciled `downloadedBytes`) | `null` | `E + 1` | `job` -> `path` |
| Cancel Request | cancellable | `null` or `W1` | `E` | `cancelled` (`enqueuePending=false`) | Retained (`W1` or `null`) | `E + 1` | Not acquired |
| Cancel Cleanup | `cancelled` | `W1` / dead owner | `cancelEpoch` | `cancelled` (`partialPath=null`, `bytes=0`) | `null` | `cancelEpoch + 1` | `job` -> `path` |

---

## 4. Crash & Race Timelines

- **Cancel vs. Rename:** Serialized in `Isar.writeTxn` at `verifying -> reconciling_library`: either `cancelJob` commits first (`W1` aborts before `Files.move`) or `reconciling_library` commits first (`cancelJob` is a no-op).
- **Crash after `Files.move`, before `Song` upsert:** `reconciling_library` + `DestinationReservation(jobA)` + `.flac` on disk -> recovery sees `destExists`, upserts `Song`, marks `completed`, deletes reservation.
- **Crash between `APPEND_OR_REPLACE` and `Result.success()`:** `W1` wakes, sees `retrying`: if `now < nextRetryAt`, returns `Result.success()` (unblocking `W2`); if `now >= nextRetryAt`, claims and runs (`W2` no-op).

---

## 5. Required Tests & Acceptance Criteria

### A. Windows (Real Isar)
1. Canonical 6-field `jobId` & 64-char SHA-256 `.partial` isolation + deduplication.
2. `DestinationReservation` concurrent `jobA`/`jobB` collision & deadlock-free fallback release-and-retry.
3. Linearizable `cancelJob` vs `verifying -> reconciling_library`; idempotent `cancelJob`; stale `(W0, E)` rejection.
4. `workManagerEnqueuePending` cross-isolate watcher (6 cases) & `verifying -> queued` Stage 5B `416` recovery.

### B. Android Instrumented / On-Device (JDK 17 + Android SDK + Device/Emulator)
1. Correlated quiescence ack, destroyed `FlutterEngine`, unresponsive Dart -> poisoned lock (blocks retries, `jobB` unaffected, clears only on `adb shell am kill` + relaunch).
2. `Files.move` without `REPLACE_EXISTING` (`FileAlreadyExistsException`) & crash between `Files.move` and `Song` upsert.
3. `APPEND_OR_REPLACE` `setInitialDelay` anchor on `BLOCKED` successors & `STOP_REASON_TIMEOUT` / `STOP_REASON_CONSTRAINT_CONNECTIVITY` (`ENQUEUED` without duplicate enqueue).

### C. Explicitly Unresolved Platform Limitations
1. **WorkManager 2.10.0 `setInitialDelay` clock origin on `BLOCKED` successors** (requires instrumented test).
2. **Cross-engine Isar `watch()` delivery latency on Android** (requires dual-engine test).
3. **Host Android build environment** (JDK 17, Android SDK `platforms;android-37`, `ndk;28.2.13676358`, and device/emulator must be provisioned before on-device Stage 5D.2b verification).

**Stopped for review. No source code, schema, Gradle, manifest, or test files were modified.**
