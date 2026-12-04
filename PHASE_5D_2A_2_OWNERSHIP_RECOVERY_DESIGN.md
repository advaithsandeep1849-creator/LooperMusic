# PHASE 5D.2A.2 — WORKMANAGER OWNERSHIP & CRASH-RECOVERY ARCHITECTURE

**Repository:** `C:\Users\advai\.gemini\antigravity\scratch\Music-Research\Looper`  
**Milestone:** 5D.2a.2 (Design Only — No Source, Gradle, Manifest, Schema, or Test Edits)  
**Inputs:** `PHASE_5D_1_1_ARCHITECTURE_CORRECTION.md`, `PHASE_5D_2A_IMPLEMENTATION_REPORT.md`, `PHASE_5D_2A_1_ANDROID_VALIDATION_REPORT.md`

---

## 1. WorkManager `WorkInfo.State` Analysis & Transition Table

| `WorkInfo.State` | Meaning in Looper | Expected `DownloadJob.status` | Recovery / Scheduling Action |
| :--- | :--- | :--- | :--- |
| **`ENQUEUED`** | Work is queued in WorkManager (waiting for `initialDelay` or `NetworkType.CONNECTED`). | `queued`, `retrying`, or `reconciling_library` | Leave untouched; `ExistingWorkPolicy.KEEP` prevents duplicate enqueue. |
| **`RUNNING`** | `FlacDownloadWorker.doWork()` is actively executing in the live OS process. | `downloading` or `verifying` (with `activeProcessBootId == currentProcessBootId`) | **Never reset.** Live worker owns execution. |
| **`BLOCKED`** | An `APPEND_OR_REPLACE` retry successor is chained behind a currently `RUNNING` worker. | `downloading`, `verifying`, or `retrying` | Leave untouched; successor runs automatically after predecessor returns `Result.success()`. |
| **`SUCCEEDED`** | Worker returned `Result.success()`. | `completed`, `failed`, `retrying` (if chained), `reconciling_library`, or `queued` (if 10-min `onStopped` released it) | No special action; Isar holds the authoritative outcome. |
| **`FAILED`** | Worker crashed/threw an unhandled Kotlin exception before returning `Result.success()`. | May still be `downloading` / `verifying` | If `activeProcessBootId != currentProcessBootId` (or no `RUNNING` worker), recover `downloading`/`verifying` -> `queued` and re-enqueue. |
| **`CANCELLED`** | Either user called `cancelUniqueWork("flac:$jobId")` OR OS preempted via `onStopped()` at 10-min limit. | `cancelled` (if user cancelled) OR `queued` (if `onStopped()` released cleanly) OR `downloading` (if killed abruptly) | If Isar `status == cancelled`, **never resurrect**. If `downloading` from a dead process, recover to `queued`. |
| **WorkManager DB unavailable / empty** | WorkManager query fails or returns empty during startup. | Any active/pending Isar status | Startup recovery still operates safely using Isar's `activeProcessBootId != currentProcessBootId` + `epoch` CAS, then re-enqueues missing WorkManager requests. |

---

## 2. Ownership Model (`processBootId` + `activeWorkerId` + `epoch`)

1. **Process-Instance Boot ID (`processBootId`):**
   - Generated **in memory once per OS process** in `LooperApplication.onCreate()` (`UUID.randomUUID().toString()`). Never persisted as a global config; only written onto `DownloadJob.activeProcessBootId` when a worker claims a job.
   - Because Android runs `MainActivity` and `FlacDownloadWorker` in the same `com.looper.music` OS process, `job.activeProcessBootId == currentProcessBootId` proves the claiming process is still alive; `job.activeProcessBootId != currentProcessBootId` proves the previous owner OS process is dead.
2. **WorkRequest UUID (`activeWorkerId`):**
   - Assigned from `WorkerParameters.id.toString()` inside `claimForExecution()` when transitioning `queued` / due `retrying` -> `downloading`.
   - Because Looper uses `Result.success()` + `ExistingWorkPolicy.APPEND_OR_REPLACE` (never WorkManager `Result.retry()`), **each execution attempt receives a distinct `WorkRequest` UUID**.
3. **Ownership Transfer & Invalidation:**
   - Releasing a job (`completed`, `failed`, `retrying`, `reconciling_library`, or `onStopped` -> `queued`) clears `activeWorkerId = null` and `activeProcessBootId = null` and increments `epoch`.
   - `cancelJob(jobId)` sets `status = cancelled`, clears `nextRetryAt`, `activeWorkerId`, and `activeProcessBootId`, increments `epoch`, and calls `WorkManager.cancelUniqueWork("flac:$jobId")`.
   - Every subsequent `transitionState(...)` checks `expectedEpoch` (and optionally `expectedWorkerId`), preventing any stale worker from mutating Isar after ownership changes.

---

## 3. Cross-System Race Resolution (Why Query-Then-Write Fails & How This Fixes It)

### The Naive Race (Eliminated)
If Recovery queries `WorkManager` ("not `RUNNING`"), and *before* Recovery writes `queued` to Isar, a new worker starts and writes `downloading`, a blind Recovery write overwrites `downloading -> queued` and triggers a duplicate download.

### Safe Protocol: Single-Transaction Isar CAS with `processBootId` + `epoch`
Recovery **never** relies on "query `WorkManager` then blindly reset Isar":
1. **Live-process protection:** UI `recoverInterruptedJobs()` **only** attempts to reset `downloading` / `verifying` jobs where `job.activeProcessBootId != currentProcessBootId`. Any job owned by `currentProcessBootId` is untouched.
2. **Atomic CAS on stale-process jobs:** Inside a single `Isar.writeTxn`, recovery re-reads `job` and requires `job.epoch == expectedEpoch && job.activeProcessBootId != currentProcessBootId`.
   - If a cold `FlacDownloadWorker` started in the meantime and claimed the job first, it already updated `job.epoch` and `job.activeProcessBootId = currentProcessBootId` inside its own `Isar.writeTxn`.
   - Recovery's `writeTxn` sees the mismatch and **aborts cleanly without mutating the job**.
3. **Atomic recover-and-claim in cold `FlacDownloadWorker`:**
   - Inside `claimForExecution(jobId, workerId: workUuid, processBootId: bootId)` (one `Isar.writeTxn`):
     - If `job.status` is `queued`, or due `retrying`, **OR** (`(job.status == downloading || job.status == verifying)` **AND** `job.activeProcessBootId != bootId`):
       - Reconciles `downloadedBytes` against `.partial` on disk (if recovering from `downloading`/`verifying`), sets `status = downloading`, `activeWorkerId = workUuid`, `activeProcessBootId = bootId`, `nextRetryAt = null`, increments `epoch` (and increments `retryCount` **only** if `wasRetrying`).
     - If `job.status` is `downloading` / `verifying` **AND** `job.activeProcessBootId == bootId`:
       - Another live worker in **this** process owns it -> returns `null` (rejected).

---

## 4. Lifecycle Scenarios (A–H)

| Scenario | WorkManager State | Isar `DownloadJob` State | Ownership (`bootId` / `workerId`) | Epoch Behavior | Recovery / Execution Action | `.partial` File Behavior |
| :--- | :--- | :--- | :--- | :--- | :--- | :--- |
| **A. Normal app launch** | Pending jobs `ENQUEUED` or none | `queued`, `retrying`, or `reconciling_library` | `null` | Bumped only on state change | `dbInitializerProvider` reconciles `reconciling_library`, ensures WorkManager work exists for `queued`/due `retrying` (`KEEP`). | Preserved & byte-reconciled. |
| **B. WorkManager cold-starts without `MainActivity`** | `RUNNING` (`W1`) | Stale `downloading` from dead process (or `queued`) | Old `bootId != currentBootId` | `claimForExecution` bumps `epoch++` | `claimForExecution` atomically recovers stale `downloading` + claims for `W1` in one `writeTxn`. | Preserved; Stage 5B resumes from actual disk length. |
| **C. `MainActivity` launches while worker `W1` is running** | `RUNNING` (`W1`) | `downloading` | `bootId == currentBootId`, `workerId == W1` | Unchanged by UI | UI startup recovery sees `activeProcessBootId == currentProcessBootId` and **skips reset**; UI observes Isar. | Actively written by `W1`. |
| **D. Android kills process during transfer** | WorkManager reschedules `W2` (`ENQUEUED`) | `downloading` (stale) | Old `bootId` | `W2` bumps `epoch++` on claim | Next wake (`W2` or app launch) sees `oldBootId != newBootId`, reconciles `.partial` bytes, resumes via Stage 5B. | Preserved on disk; `Range: bytes=N-` + `If-Range`. |
| **E. Android stops worker at 10-min limit (`onStopped`)** | `RUNNING` -> `CANCELLED` | `downloading` -> `queued` | Cleared (`null`) in `onStopped`/cleanup | Bumped `epoch++` | Worker cancels HTTP stream/sink, releases `downloading -> queued`, enqueues `APPEND_OR_REPLACE` (`delay=0`), returns `Result.success()`. | Preserved on disk for next `Range` resume. |
| **F. Network constraints delay worker** | `ENQUEUED` (waiting `CONNECTED`) | `queued` or `retrying` | `null` | Unchanged | WorkManager holds task until OS reports connectivity. | Preserved on disk. |
| **G. User cancels during recovery** | `cancelUniqueWork` -> `CANCELLED` | `cancelled` | Cleared (`null`) | `cancelJob` bumps `epoch++` | `cancelJob` wins `writeTxn`; any recovery/claim with old `epoch` or `status == cancelled` is rejected. | Deleted safely (`isSafePartialPath`). |
| **H. User cancels while HTTP stream is active** | `cancelUniqueWork` -> `CANCELLED` | `cancelled` | Cleared (`null`) | `cancelJob` bumps `epoch++` | `CancellationToken` aborts stream/sink; worker exits without touching `Song`; `.partial` deleted. | Deleted safely (`isSafePartialPath`). |

---

## 5. Preserved Guarantees
- **Stage 5A.2:** `reconciling_library` is never claimable by `claimForExecution` and never reset by `activeProcessBootId` mismatch when `destinationPath` or `partialPath` exists on disk.
- **Stage 5B:** `Range`, `If-Range` (`ETag`/`Last-Modified`), `Content-Range`, `200`/`206`/`416` checks, and `FlacVerifier` remain unchanged.
- **Stage 5C / 5C.1:** `nextRetryAt` and `RetryPolicy` remain authoritative; `retryCount` increments **only** when a `retrying` job is claimed into `downloading`; zero arbitrary timeouts are used.

---

## 6. Proposed Isar Schema Changes (Minimal, Backwards-Compatible)
Add two nullable fields to `@collection class DownloadJob` in `lib/features/library/domain/models/models.dart`:
- `String? activeWorkerId;`
- `String? activeProcessBootId;`

Existing `DownloadJob` rows default to `null` for both fields, which is safely `!= currentProcessBootId` on upgrade.

---

## 7. Atomicity Guarantees & Remaining Limitations
- **Guaranteed:** Single-process Isar `writeTxn` serializes all claims, cancellations, and stale-process recoveries across isolates with `epoch` + `processBootId` CAS; two workers can never both claim or clobber a job.
- **Limitation 1 (Separate OS process):** The `processBootId` proof assumes `MainActivity` and `FlacDownloadWorker` run in the same Android app process (`com.looper.music`), which is true in Looper's `AndroidManifest.xml` (no `android:process` attributes on any component).
- **Limitation 2 (Force-Stop):** Android Force-Stop clears WorkManager tasks until manual app relaunch, at which point `dbInitializerProvider` recovers via `activeProcessBootId != currentProcessBootId`.

---

## 8. Android Validation Environment Requirements
To unblock Android builds and on-device POC/5D.2b validation:
1. **JDK 17** installed and on `PATH` / `JAVA_HOME`.
2. **Android SDK** configured via `ANDROID_HOME` / `flutter config --android-sdk`:
   - `platforms;android-37`
   - `build-tools` for AGP `9.3.1` / Gradle `9.5.0`
   - `ndk;28.2.13676358`
   - `platform-tools` (`adb`)
3. **Physical Android device** (API 29–37, USB debugging) or **Android Emulator AVD** (API 29+).

---

## 9. Recommended Implementation Sequence & Explicit Acceptance Criteria
1. **Environment Unlock + 5D.2a POC Verification:** Install JDK 17 + Android SDK + emulator/device -> build APK and run `FlacPocWorker` on Android (verifying all 8 POC scenarios from `PHASE_5D_2A_1_ANDROID_VALIDATION_REPORT.md`).
2. **Stage 5D.2b-1 (Schema & Ownership Store):** Add `activeWorkerId` / `activeProcessBootId` to `DownloadJob`, implement `processBootId` + `epoch` CAS in `claimForExecution` and `recoverInterruptedJobs`, and verify with cross-isolate Isar tests.
3. **Stage 5D.2b-2 (WorkManager Single-Owner Integration):** Implement `FlacDownloadWorker`, `APPEND_OR_REPLACE` retry scheduling, `onStopped()` graceful stream shutdown, and UI Isar observation on Android.
4. **Stage 5D.2b-3 (On-Device Acceptance Matrix):** Pass process kill during transfer, process kill during `retrying`, UI launch during active worker, 10-min `onStopped` preemption, reboot, network toggle, and active cancellation on real Android hardware/emulator.
