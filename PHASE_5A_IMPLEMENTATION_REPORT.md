# PHASE 5A IMPLEMENTATION REPORT — Persistent FLAC DownloadJob Queue & Startup Recovery

**Repository:** `C:\Users\advai\.gemini\antigravity\scratch\Music-Research\Looper`  
**Milestone:** 5A (Persistent FLAC `DownloadJob` Queue & Startup Recovery)  
**Scope:** Stage 5A only. No HTTP resume, retry/backoff, `WorkManager`, or Android foreground service changes were implemented, and the existing YouTube Music AAC/Opus download lifecycle remains unchanged.

---

## 1. Summary of Implemented Changes

### 1.1 Isar Schema & Persistence Model
- **`lib/features/library/domain/models/models.dart`**
  - Added `@collection class DownloadJob` (`L517–560`) with:
    - `@Index(unique: true) late String jobId`
    - Composite identity fields: `providerId`, `serverId`, `sourceTrackId`, plus `requestId`
    - Track metadata: `title`, `artist`, `album`, `durationMs`, `year`, `thumbnail`, `isrc`, `preferredFormat = 'flac'`
    - Transfer & resume metadata fields (for persistence and Stage 5B readiness): `partialPath`, `destinationPath`, `downloadedBytes`, `expectedBytes`, `etag`, `lastModified`
    - Lifecycle & concurrency fields: `@Index() late String status`, `int epoch = 0`, `int retryCount = 0`, `failureReason`, `@Index() late DateTime createdAt`, `late DateTime updatedAt`
- **`lib/features/library/domain/models/models.g.dart`**
  - Regenerated via `dart run build_runner build --delete-conflicting-outputs` to include `DownloadJobSchema`.
  - Unrelated Riverpod `*.g.dart` files were left unmodified.
- **`lib/core/services/storage/db_service.dart`**
  - Registered `DownloadJobSchema` in `Isar.open([...])`.

### 1.2 `DownloadJobStore` Abstraction & Implementations
- **`lib/features/online/data/download_job_store.dart`**
  - Defined `DownloadJobStatus`: `queued`, `downloading`, `verifying`, `completed`, `failed`, `cancelled`, and `activeOrPending`.
  - Defined `DownloadJobStore` interface with:
    - `DownloadJobStore.buildJobId({required String providerId, required String serverId, required String sourceTrackId})`: creates a deterministic composite job ID rather than relying solely on `song.videoId`.
    - `DownloadJobStore.isSafePartialPath(String partialPath, Directory expectedDownloadDir)`: canonicalizes paths and verifies that `partialPath` is strictly inside `expectedDownloadDir` and ends with `.partial`, rejecting path traversal and non-`.partial` files.
    - `enqueueIfAbsent(...)`, `getByJobId(...)`, `transitionState(...)`, `cancelJob(...)`, `recoverInterruptedJobs()`, and `cleanupOrphanPartials(Directory downloadDir)`.
  - Implemented `IsarDownloadJobStore`:
    - Transactional `enqueueIfAbsent` and epoch-checked `transitionState` inside `Isar.writeTxn`.
    - `cancelJob` transitions to `cancelled` and increments `epoch`.
    - `recoverInterruptedJobs` queries `queued`, `downloading`, and `verifying` jobs, reconciles `downloadedBytes` against the actual `.partial` file length on disk (clearing `partialPath` when 0 bytes / missing), resets `downloading` and `verifying` jobs to `queued`, and increments `epoch`. Cancelled, completed, and failed jobs are never resurrected.
    - `cleanupOrphanPartials` deletes only `.partial` files inside `downloadDir` (validated via `isSafePartialPath`) that are not referenced by active/pending jobs.
  - Implemented `InMemoryDownloadJobStore` with identical semantics and real filesystem checks for `recoverInterruptedJobs` and `cleanupOrphanPartials` so unit tests run deterministically without native Isar binaries.

### 1.3 `DownloadsNotifier` Lossless Queue Integration
- **`lib/features/online/data/online_downloader.dart`**
  - Added `@visibleForTesting static DownloadJobStore? jobStoreOverride;` and `@visibleForTesting static Directory Function()? downloadDirectoryOverride;`.
  - Added `enqueueLossless(OnlineSong song, {String? serverId, String? sourceTrackId, String? isrc})`:
    - Computes composite `jobId` via `DownloadJobStore.buildJobId(providerId: 'opensubsonic', ...)`.
    - Persists the `DownloadJob` via `_jobStore.enqueueIfAbsent(...)` before starting any network operation, preventing duplicates without merging distinct recordings/servers.
  - Added `recoverPersistedLosslessJobs()`:
    - Runs `_jobStore.recoverInterruptedJobs()` and `_jobStore.cleanupOrphanPartials(dir)`, restores recovered jobs into the in-memory queue, and invokes `_pumpQueue()`.
  - Updated `cancel(String id)` to persist cancellation via `_jobStore.cancelJob(id)` for lossless jobs.
  - Updated `_executeDownload(...)` to perform epoch-guarded state transitions (`downloading` -> `verifying` -> `completed` / `failed`), validate `.partial` paths with `DownloadJobStore.isSafePartialPath` before cleanup, and only mark `completed` after FLAC verification and Isar `Song` insertion succeed.
  - Left `enqueue(OnlineSong song)` (YouTube Music AAC/Opus lifecycle) untouched.

---

## 2. Verification & Test Results

### 2.1 Static Analysis
- Command: `flutter analyze`
- Result: `No issues found! (ran in 4.5s)`

### 2.2 Targeted Tests (Stage 5A + FLAC / Provider Suites)
- Command:
  ```text
  flutter test test/download_job_store_test.dart test/flac_verifier_test.dart test/open_subsonic_provider_test.dart test/recording_identifier_test.dart test/audio_source_provider_test.dart
  ```
- Result: **75 passed, 0 failed** (`00:02 +75: All tests passed!`)
- New tests added in `test/download_job_store_test.dart` (8 tests):
  1. `buildJobId produces distinct stable IDs per provider, server, track`
  2. `enqueueIfAbsent persists job and prevents duplicates without merging distinct recordings`
  3. `recoverInterruptedJobs resets downloading and verifying jobs and reconciles partial bytes`
  4. `cancelJob prevents resurrection on recovery and rejects stale async epoch transitions`
  5. `isSafePartialPath rejects traversal and non-partial paths`
  6. `cleanupOrphanPartials removes unreferenced .partial files only`
  7. `enqueueLossless persists job and recoverPersistedLosslessJobs restores interrupted queue`
  8. `enqueueLossless deduplicates identical provider/server/track without affecting YouTube path`

### 2.3 Full Test Suite
- Command: `flutter test`
- Result: **129 passed, 9 failed** (`00:49 +129 -9: Some tests failed.`)
- Comparison to established baseline (`121 passed, 9 pre-existing failed`):
  - **+8 new passing tests** from `test/download_job_store_test.dart`.
  - **0 new failures** introduced.
  - The 9 failures are the pre-existing failures (`home_skeletons_test.dart` x1, `queue_bottom_sheet_test.dart` x1, `fluid_player_horizontal_swipe_test.dart` x7).

---

## 3. Known Limitations & Out-of-Scope Items (Deferred to Later Stages)
- **Isar integration on desktop host:** `IsarDownloadJobStore` compiles cleanly and uses generated `DownloadJobSchema`, while unit tests exercise `InMemoryDownloadJobStore` because native Isar binaries are not bundled on the desktop test host. Device/emulator verification of `IsarDownloadJobStore` remains recommended.
- **Deferred beyond Stage 5A:** HTTP `Range` resume (`Stage 5B`), retry/backoff policies, `WorkManager` / Android foreground service execution, and UI wiring for `enqueueLossless` / `recoverPersistedLosslessJobs` startup invocation.
