# PHASE 5D.2A.12 — DESTINATION RESERVATION & CANCELLATION BRIDGE AUDIT

**Repository:** `C:\Users\advai\.gemini\antigravity\scratch\Music-Research\Looper`  
**Milestone:** 5D.2a.12 (Design Only — No Source Code, Schema, Gradle, Manifest, or Test Edits)  
**WorkManager Version:** `androidx.work:work-runtime-ktx:2.10.0` (`android/app/build.gradle.kts`)  
**Inputs:** `PHASE_5D_2A_11_PATH_EXCLUSIVITY_QUIESCENCE_AUDIT.md`, `lib/features/online/data/online_downloader.dart`, `lib/features/online/data/download_job_store.dart`

---

## 1. Race-Safe Destination-Path Exclusivity

Stage 5D.2a.11 isolated `.partial` paths, but two concurrent jobs (`jobA`, `jobB`) with identical sanitized `Artist - Title` could still race to select and overwrite the same `destinationPath`.

### Destination Reservation Protocol
1. **Per-Canonical-Destination Mutex (`destMutex(canonicalDestPath)`):**
   - Added to `JobLockManager` in fixed global lock order: **`jobMutex(jobId)` -> `pathMutex(canonPartial)` -> `destMutex(canonDest)`** (released in reverse order).
2. **Persistent Isar `DestinationReservation` Collection:**
   - `@collection class DestinationReservation` with `@Index(unique: true) late String canonicalDestPath;`, `late String jobId;`, `String? ownerWorkerId;`, `String? ownerProcessInstanceId;`, `late String status;` (`reserved`, `committed`), `late DateTime createdAt;`.
   - Isar's unique index serializes concurrent reservations across isolates/workers.
3. **Atomic No-Overwrite Rename (Android API 29+):**
   - POSIX `rename(2)` silently overwrites an existing target. `JobFileExecutor.renamePartialToFinal` **must** use `java.nio.file.Files.move(partial, dest)` **without** `StandardCopyOption.REPLACE_EXISTING` (throws `FileAlreadyExistsException` atomically if `dest` exists).
4. **Protocol Steps (Under `jobMutex` -> `pathMutex` -> `destMutex`):**
   - **Reserve (in `Isar.writeTxn`):** Check `DestinationReservation`, `Song` table, and disk.
     - If `canonDest` is free (or already reserved by this `jobId`): insert/update `DestinationReservation(canonDest, jobId, status: reserved)` and transition `DownloadJob` `verifying -> reconciling_library` (`destinationPath = canonDest`, `epoch++`, retaining `W1`).
     - If `canonDest` is reserved/owned on disk by a **different** recording (`otherJobId != jobId` / different `Song`): disambiguate to `<stem> (${sha256Prefix8(jobId)}).flac` and reserve that path instead.
     - If existing `.flac` belongs to the **same** recording (`jobId` / `sourceTrackId`): follow Stage 5A.2 idempotent `Song` reconciliation without overwriting.
   - **Revalidate & Atomic Rename (Outside Isar Txn):** Re-verify `job.status == reconciling_library && job.activeWorkerId == W1 && reservation.jobId == jobId`, then execute `Files.move(partial, dest)` (no `REPLACE_EXISTING`).
   - **Revalidate, `Song` Upsert & Release (in `Isar.writeTxn`):** Re-verify `(W1, epoch, reservation.jobId == jobId)`, upsert `Song`, set `DownloadJob.status = completed` (clear `partialPath` & ownership, `epoch++`), and delete `DestinationReservation` (since `Song` now owns `canonDest`).
5. **Crash Recovery:**
   - *Crash after reservation, before rename:* `DestinationReservation(jobA)` stays in Isar so `jobB` cannot claim `canonDest`; recovery completes `jobA` rename + `Song` upsert.
   - *Crash after rename, before `Song` upsert:* `.flac` exists on disk + `reconciling_library` + `DestinationReservation(jobA)`; recovery sees matching reservation, upserts `Song`, marks `completed`, and deletes reservation.

### Concurrent `jobA` / `jobB` Collision Timeline
1. `jobA` and `jobB` (different `jobId`s, same `Artist - Title`) both finish `verifying` and request `destMutex(".../Artist - Title.flac")`.
2. `jobA` acquires `destMutex` first, inserts `DestinationReservation(".../Artist - Title.flac", jobId: jobA)` in `Isar.writeTxn`, renames atomically via `Files.move`, upserts `Song`, marks `completed`, releases `DestinationReservation`, and unlocks `destMutex`.
3. `jobB` acquires `destMutex`, sees `Song` / `.flac` on disk (or `DestinationReservation(jobA)` if `jobA` crashed mid-reconciliation), disambiguates to `Artist - Title (<hashB8>).flac`, reserves `destMutex` for the disambiguated path, and never overwrites `jobA`.

---

## 2. Concrete Cancellation Bridge

| Mechanism | Role in Hybrid Design |
| :--- | :--- |
| **1. Native `CancellationSignalRegistry`** (`LooperApplication`) | `ConcurrentHashMap<String, AtomicBoolean>` keyed by `"$jobId:$workerId"`. `FlacDownloadWorker.onStopped()` sets `true` **synchronously** (zero IPC, works even if `FlutterEngine` is destroyed or Dart is hung). |
| **2. Fire-and-forget `MethodChannel` push** | `onStopped()` posts `channel.invokeMethod("cancelTransfer", ...)` on `Dispatchers.Main` without awaiting a reply, waking an idle/awaiting Dart isolate immediately. |
| **3. Dart `CancellationToken`** | Holds `_localCancelled` (set by push) + checks native `CancellationSignalRegistry` before every chunk write and stage transition. |

- **Engine destroyed / Dart isolate unresponsive:** `onStopped()` never awaits a MethodChannel response. `doWork()`'s `finally { withContext(NonCancellable) { ... } }` awaits Dart's quiescence signal up to a bounded wait; if Dart does not confirm `sinkClosed == true`, `JobLockManager` marks the job **`poisoned`** and keeps `jobMutex` + `pathMutex` locked for the OS process lifetime. Cancellation deletion is **never** authorized before quiescence.

---

## 3. Exact Quiescence & Filesystem Mutation Rules

Inside Dart's single-writer transfer `try / finally`:
1. **Final network callback:** `await streamSubscription.cancel()` + `httpClient.close(force: true)`.
2. **Final `sink.add`:** Sequential `StreamSubscription` / `await for` checks `cancelToken.isCancelled` before `sink.add(chunk)`; after `cancel()`, no further `onData` fires.
3. **Pending writes drained:** `await sink.done` (or pending write future completes) without overlapping `sink.add` calls.
4. **Successful `await sink.flush()`**.
5. **Successful `await sink.close()`** (returns normally; if it throws or exceeds `sinkCloseTimeout`, mark **`poisoned`** and keep locks held).
6. **Quiescent point:** Worker is **quiescent** iff (1)–(5) all completed normally (`sinkClosed == true`).
7. **Deletion authorized:** Only **after** quiescence may `JobFileExecutor.deletePartial` run.

---

## 4. Complete Job Identity & Collision-Safe Partial Paths

- **Evaluated components:** `providerId`, `serverId`, `sourceTrackId`, `outputFormat` (`preferredFormat`), `qualityPreference` (e.g., `lossless`), and `destinationRootId` (download directory identity if configurable).
- **Canonical `jobId`:** `<providerId>:<serverId>:<sourceTrackId>:<outputFormat>:<qualityPreference>` (so the same recording in two different formats/qualities creates two isolated jobs rather than colliding).
- **Collision-safe `.partial` path:** Persist `partialPath = <downloadDir>/.looper_part_${sha256Hex(jobId)}.partial` (full 64-char SHA-256 hex digest — zero truncation collision risk, well within 255-byte filename limits) in `DownloadJob` (`Isar.writeTxn`), replacing shortened-hash-only naming.

---

## 5. Process-Recovery Distinctions & Accurate UI Messaging

1. **Activity recreation:** UI rebuilt; OS process, `processInstanceId`, and `JobLockManager` survive.
2. **FlutterEngine destruction:** Engine torn down; OS process and `JobLockManager` survive.
3. **Worker cancellation:** `WorkRequest` stopped; OS process and `JobLockManager` survive.
4. **Process death (`SIGKILL`/OOM):** Kernel terminates OS process and closes all file descriptors.
5. **Force-stop:** OS kills process, closes descriptors, and cancels `JobScheduler` tasks.
6. **New process creation (`LooperApplication.onCreate`):** Fresh `processInstanceId` + empty `JobLockManager` (**only** event clearing poisoned locks).

- **Accurate UI Message (removing the app from Recent Apps does NOT guarantee process death):**  
  `"Download file handle is stuck. Open Android Settings -> Apps -> Looper -> Force Stop, then reopen Looper to recover."`

---

## 6. `verifying`-State Recovery Comparison

| Approach | Behaviour | Safety Assessment |
| :--- | :--- | :--- |
| **Option A: Direct local re-verification** | Runs `FlacVerifier.verifyFile()` directly on `.partial` without network check. | **Weaker:** Cannot detect if server track (`ETag` / `Last-Modified`) changed before finalization. |
| **Option B: Return `verifying -> queued` & re-enter Stage 5B (Recommended)** | Reconciles `downloadedBytes`, sends `Range: bytes=N-` + `If-Range`. | **Safer:** Detects changed server representation (`200 OK` restart), and on `416` runs `FlacVerifier.verifyFile()` without re-downloading valid bytes, preserving all Stage 5A.2 & 5B.1 guarantees. |

---

## 7. Required Tests & Acceptance Criteria

### A. Windows (Real Isar)
1. Two jobs racing for one `destinationPath` (`DestinationReservation` unique index disambiguates `jobB`).
2. `DestinationReservation` surviving crash before rename and between rename and `Song` upsert.
3. Different `jobId`s for same `sourceTrackId` with different `outputFormat`/`qualityPreference`; full 64-char SHA-256 `.partial` paths.
4. `verifying -> queued` recovery re-entering Stage 5B `416` + `FlacVerifier` path.
5. Exact lock order (`jobMutex` -> `pathMutex` -> `destMutex`) and epoch/ownership tables.

### B. Android Instrumented / On-Device (JDK 17 + Android SDK + Device/Emulator)
1. Atomic no-overwrite `Files.move` (fails with `FileAlreadyExistsException` if destination exists).
2. Hybrid cancellation bridge with live Dart isolate, destroyed `FlutterEngine`, and unresponsive Dart isolate (`poisoned` lock).
3. Stream `cancel()` -> pending writes drain -> `flush()` -> `close()` ordering before deletion.
4. Poisoned lock surviving Activity/engine recreation and clearing only on actual OS process restart (`adb shell am kill`).

### C. Acceptance Criteria & Unresolved Risks
- **Acceptance:** Stage 5A.2, 5B.1, 5C.1, and Desktop execution unchanged; all Windows and Android tests pass on real Android hardware/emulator.
- **Unresolved Risks:** (1) WorkManager 2.10.0 `setInitialDelay` anchor on `BLOCKED` successors, (2) cross-engine Isar `watch()` delivery latency on Android, (3) JDK 17 / Android SDK provisioning on current host.

**Stopped for review. No source code, schema, Gradle, manifest, or test files were modified.**
