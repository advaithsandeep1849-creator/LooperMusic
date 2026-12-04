# PHASE 5D.2A.11 — PATH EXCLUSIVITY, CANCELLATION QUIESCENCE & PROCESS RECOVERY AUDIT

**Repository:** `C:\Users\advai\.gemini\antigravity\scratch\Music-Research\Looper`  
**Milestone:** 5D.2a.11 (Design Only — No Source Code, Schema, Gradle, Manifest, or Test Edits)  
**WorkManager Version:** `androidx.work:work-runtime-ktx:2.10.0` (`android/app/build.gradle.kts`)  
**Inputs:** `PHASE_5D_2A_10_LOCK_ORDERING_POISONED_ORPHAN_AUDIT.md`, `lib/features/online/data/online_downloader.dart`, `lib/features/online/data/download_job_store.dart`

---

## 1. Persistent Path Exclusivity

### Job-Specific `.partial` Paths & Transactional Ownership
Deriving `.partial` from sanitized title/artist (`${finalFile.path}.partial`) allows two different `jobId`s with identical metadata to collide on disk after a lock release.

1. **Job-specific `.partial` naming:** New jobs assign `<downloadDir>/.looper_part_${sha256Prefix16(jobId)}.partial` (and persist `job.partialPath` in `Isar.writeTxn`).
2. **Legacy `.partial` migration/recovery:** Existing `DownloadJob` rows with legacy `job.partialPath` (`.flac.partial`) keep their persisted `partialPath` until completion/cancellation so no resumed bytes are lost; new/reset jobs use `.looper_part_<hash>.partial`.
3. **Retry exclusivity:** Retries (`retrying -> downloading`) reuse the same `DownloadJob` row and `job.partialPath`; no other `jobId` can ever generate `.looper_part_${sha256Prefix16(jobId)}.partial`.
4. **Deduplication:** Two requests for the same recording share `<providerId>:<serverId>:<sourceTrackId>` (`jobId`), deduplicated by `@Index(unique: true) jobId` in `enqueueIfAbsent`.
5. **Final destination (`destinationPath`) collision resolution:** Before `verifying -> reconciling_library`, `W1` checks `destinationPath` in Isar and on disk. If another `jobId` already owns or wrote that `.flac` path, `W1` disambiguates `destinationPath` to `<stem> (${sha256Prefix8(jobId)}).flac` (never overwriting an existing valid `.flac` belonging to a different track).
6. **Orphan cleanup safety:** `cleanupOrphanPartials()` acquires `tryLock(pathMutex(canonPath))` and checks Isar: a `.partial` is deleted **only** if `isSafePartialPath(path, dir)` is `true` AND **zero** `DownloadJob`s reference `canonPath` (or only `cancelled`/`failed` with `activeWorkerId == null` and `!isPoisoned`) AND no active/pending/poisoned job matches its `jobId` hash.

### Collision Matrix

| Case | `.partial` Path | `destinationPath` | Resolution |
| :--- | :--- | :--- | :--- |
| **Two different `jobId`s, identical `Artist - Title`** | Disjoint: `.looper_part_<hashA>.partial` vs `.looper_part_<hashB>.partial` | `Artist - Title.flac` vs `Artist - Title (<hashB8>).flac` | Zero `.partial` collision; `.flac` disambiguated safely. |
| **Same `jobId` queued twice** | Same `jobId` | Same `destinationPath` | `enqueueIfAbsent` deduplicates in Isar (`created = false`). |
| **Job targeting an existing library `.flac` (same `jobId`)** | `.looper_part_<hash>.partial` | Existing `.flac` | Stage 5A.2 idempotent `Song` reconciliation without destructive overwrite. |

---

## 2. Cancellation Quiescence

### Signalling & Single-Writer Loop
- `cancelJob(jobId)` commits `status = cancelled`, `epoch = E + 1` (`cancelEpoch`), retains `activeWorkerId = W1`, and calls `WorkManager.cancelUniqueWork("flac:$jobId")`.
- WorkManager invokes `FlacDownloadWorker.onStopped()`, which synchronously signals `dartCancelToken.cancel()` on the worker's `FlutterEngine` (and cancels `doWork()`'s coroutine `Job`).
- Inside `W1`, **only one sequential `await for (final chunk in stream)` loop** writes to `IOSink` (no concurrent `sink.add` callbacks).
- **Quiescence Definition:** `W1` is **quiescent** iff: (1) its HTTP `StreamSubscription` is cancelled and the sequential download loop has exited, AND (2) `IOSink.flush()` + `IOSink.close()` have returned normally (`sinkClosed == true`). Only **after** quiescence may `JobFileExecutor.deletePartial` run.

### Cancellation Behaviour Across All 8 I/O Boundaries

| Boundary | Exact Cancellation Behaviour |
| :--- | :--- |
| **1. During network chunk reception** | `streamSubscription.cancel()` / `HttpClientRequest.abort()` stops socket reads; loop exits to `finally`. |
| **2. Between receiving & writing a chunk** | `if (cancelToken.isCancelled) break;` executes immediately before `sink.add(chunk)`; chunk is discarded. |
| **3. During `sink.add(chunk)`** | Synchronous in single-writer Dart loop; loop checks `cancelToken.isCancelled` immediately after `sink.add` and exits before next chunk. |
| **4. During `IOSink.flush()`** | `await sink.flush()` completes (or throws) in `finally` before `sink.close()`. |
| **5. During `IOSink.close()`** | `await sink.close()` runs in `finally` (bounded by `sinkCloseTimeout` **only** to detect a hung handle and poison the lock — never to steal ownership). |
| **6. Transitioning to `verifying`** | `transitionState(verifying, expectedEpoch: E, expectedWorkerId: W1)` fails atomically (`E != cancelEpoch`). |
| **7. Racing retry scheduling** | `transitionState(retrying, expectedEpoch: E, expectedWorkerId: W1)` fails atomically (`E != cancelEpoch`); `W2` is not enqueued. |
| **8. Racing reconciliation** | If already `reconciling_library`, `cancelJob` is a Stage 5A.2 no-op. If before `reconciling_library`, `transitionState(reconciling_library, expectedEpoch: E)` fails atomically. |

---

## 3. Poisoned Lock & Actual Process Restart

| Lifecycle Event | Clears Poisoned Lock? | Why |
| :--- | :--- | :--- |
| **Activity recreation** | **No** | Same OS process (`processInstanceId` unchanged); `JobLockManager` stays intact. |
| **FlutterEngine destruction / recreation** | **No** | Same OS process; kernel file descriptor may still be open. |
| **Worker stop (`onStopped` / return)** | **No** | Same OS process. |
| **OS process death (`SIGKILL` / OOM / Force-Stop)** | *(Process ends)* | Linux kernel closes all open file descriptors of the dead process. |
| **New OS process creation (`LooperApplication.onCreate`)** | **Yes** | Generates new `processInstanceId` and fresh empty `JobLockManager`. |

- **UI Message (when poisoned):** `"File handle stuck — force-close Looper from Android Recent Apps or App Info (Force Stop) and reopen to recover."`
- **Process-Death Proof:** Startup recovery verifies `job.activeProcessInstanceId != currentProcessInstanceId`, proving the old OS process terminated and no old writer can hold an open handle.

---

## 4. Canonical Epoch & Ownership Specification

| Transition | Prior Status | Expected `activeWorkerId` | Expected `processInstanceId` | Expected `epoch` | New Status | New Owner | New `epoch` | FS Access Allowed? | Native Locks Held? |
| :--- | :--- | :--- | :--- | :--- | :--- | :--- | :--- | :--- | :--- |
| `queued -> downloading` | `queued` | `null` | `null` | `E` | `downloading` | `W1`, `curId` | `E + 1` | Yes (after commit) | `jobMutex` + `pathMutex` |
| `retrying -> downloading` | `retrying` (`now >= nextRetryAt`) | `null` | `null` | `E` | `downloading` (`retryCount++`) | `W1`, `curId` | `E + 1` | Yes (after commit) | `jobMutex` + `pathMutex` |
| `downloading -> verifying` | `downloading` | `W1` | `curId` | `E` | `verifying` | `W1`, `curId` | `E + 1` | Read-only (`FlacVerifier`) | `jobMutex` + `pathMutex` |
| `verifying -> reconciling_library` | `verifying` | `W1` | `curId` | `E` | `reconciling_library` | `W1`, `curId` | `E + 1` | Yes (rename after commit) | `jobMutex` + `pathMutex` |
| `reconciling_library -> completed` | `reconciling_library` | `W1` (or `recoveryToken`) | `curId` | `E` | `completed` | `null` | `E + 1` | No (rename done before commit) | `jobMutex` + `pathMutex` |
| `downloading -> retrying` | `downloading` | `W1` | `curId` | `E` | `retrying` (`nextRetryAt`, `enqueuePending=true`) | `null` | `E + 1` | No (preserve `.partial`) | `jobMutex` + `pathMutex` |
| `downloading -> queued` (clean stop) | `downloading` | `W1` | `curId` | `E` | `queued` (reconciled `downloadedBytes`) | `null` | `E + 1` | No (sink already closed) | `jobMutex` + `pathMutex` |
| `any cancellable -> cancelled` | `queued`/`retrying`/`failed`/`downloading`/`verifying` | `null` or `W1` | `null` or `curId` | `E` | `cancelled` | **Retained (`W1` if owned, else `null`)** | `E + 1` (`cancelEpoch`) | **No** (until `W1` quiescent) | Not acquired by `cancelJob` |
| `cancelled -> cleanup complete` | `cancelled` | `W1` (or dead-owner recovery) | `curId` (or `oldId != curId`) | `cancelEpoch` | `cancelled` (`partialPath=null`, `downloadedBytes=0`) | `null` | `cancelEpoch + 1` | Yes (delete before commit) | `jobMutex` + `pathMutex` |
| `interrupted -> recovered` | `downloading` / `verifying` | `oldW` | `oldId != curId` (or `!isLive`) | `E` | `queued` (reconciled `downloadedBytes`) | `null` | `E + 1` | Read-only size check | `jobMutex` + `pathMutex` |

*(Repeated `cancelJob` when `status == cancelled` is a no-op returning `E` without incrementing `epoch`.)*

---

## 5. Updated Crash-Consistency Matrix

| Crash Boundary | Disk State | Isar State | Lock State | Recovery Action |
| :--- | :--- | :--- | :--- | :--- |
| **Path reservation** | No `.partial` | `queued` (`partialPath` set or `null`) | Released on crash | Next claim assigns/reuses `job.partialPath`. |
| **Partial creation / write** | Partial bytes in `.looper_part_<hash>.partial` | `downloading`, `W1`, `oldId` | Released on process death | `oldId != curId` -> reconciles `downloadedBytes` -> `queued`. |
| **Retry handoff** | `.partial` preserved | `retrying`, `nextRetryAt`, `enqueuePending=true` | `null` | WorkManager `W2` or UI reconciler (`KEEP`) resumes at `nextRetryAt`. |
| **Cancel during write / sink close** | `.partial` exists | `cancelled`, `W1`, `oldId` | Released on process death | `oldId != curId` -> deletes `.partial` under locks -> clears ownership. |
| **Cancellation deletion** | `.partial` deleted or present | `cancelled`, `W1`, `oldId` | Released on process death | Idempotent delete (`!existsSync()` = ok) -> clears ownership. |
| **Verification** | `.partial` complete | `verifying`, `W1`, `oldId` | Released on process death | `oldId != curId` -> recovers `queued` -> Stage 5B `416` + `FlacVerifier` resumes without redownloading. |
| **Rename / Song upsert** | `.partial` or `.flac` | `reconciling_library`, `W1`, `oldId` | Released on process death | Recovery claims `reconciling_library`, completes Stage 5A.2 rename + idempotent `Song` upsert -> `completed`. |
| **Orphan cleanup** | `.partial` deleted or present | No referencing row | Released on process death | Next `cleanupOrphanPartials` under `pathMutex` cleans if unreferenced. |
| **Process death while poisoned** | `.partial` present | `downloading` or `cancelled`, `W1`, `oldId` | Fresh `JobLockManager` in new process | `oldId != curId` -> kernel closed old handle -> recovers safely. |

---

## 6. Required Tests & Acceptance Criteria

### A. Windows (Real Isar)
1. Two jobs with identical sanitized `Artist - Title` -> disjoint `.partial` paths and disambiguated `.flac` destinations.
2. Retry preserving exclusive `partialPath`; `enqueueIfAbsent` deduplication for identical `jobId`.
3. Orphan cleanup racing path reservation; missing Isar row; malformed filename (`!isSafePartialPath`).
4. Cancellation at all 8 I/O boundaries; repeated `cancelJob` preserving `cancelEpoch`; stale `W0` rejected after `W2` claim.
5. Exact `E -> E + 1` epoch assertions across all 10 transitions in Section 4.

### B. Android Instrumented / On-Device (JDK 17 + Android SDK + Device/Emulator)
1. Cancellation during `IOSink.close()` and `close()` timeout -> poisoned lock behaviour (retries blocked, UI message shown, unrelated `jobB` continues).
2. Worker stop (`onStopped`) vs actual OS process death (`adb shell am kill`) while poisoned -> poisoned lock survives `onStopped`/engine destroy and clears only on new `processInstanceId`.
3. Process death during write, cancel delete, `verifying`, `reconciling_library` rename, and `Song` upsert.

### C. Explicit Acceptance Criteria
- Stage 5A.2, 5B.1, 5C.1, and Desktop execution remain unchanged.
- All Windows and Android tests pass on real Android hardware/emulator (JDK 17 + Android SDK `platforms;android-37` + `ndk;28.2.13676358` + `adb`).
- **Unresolved Risks:** (1) WorkManager 2.10.0 `setInitialDelay` anchor on `BLOCKED` successors, (2) cross-engine Isar `watch()` latency on Android, (3) Android SDK/JDK provisioning on current host.

**Stopped for review. No source code, schema, Gradle, manifest, or test files were modified.**
