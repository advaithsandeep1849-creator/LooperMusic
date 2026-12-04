# PHASE 5A.1 CORRECTION REPORT — Startup Recovery Wiring, Real Isar Integration Tests & File/DB Reconciliation

**Repository:** `C:\Users\advai\.gemini\antigravity\scratch\Music-Research\Looper`  
**Milestone:** 5A.1 (Stage 5A Correction Pass)  
**Scope:** Stage 5A.1 only. No HTTP `Range` resume, retry/backoff, `WorkManager`, or Android foreground service changes were implemented, and the existing YouTube Music AAC/Opus lifecycle remains unchanged.

---

## 1. Exact Files Changed / Added
- [lib/main.dart](file:///C:/Users/advai/.gemini/antigravity/scratch/Music-Research/Looper/lib/main.dart) — Wired automatic startup recovery into `dbInitializerProvider`.
- [lib/features/online/data/download_job_store.dart](file:///C:/Users/advai/.gemini/antigravity/scratch/Music-Research/Looper/lib/features/online/data/download_job_store.dart) — Added `DownloadJobStatus.reconcilingLibrary`, included it in `activeOrPending`, prevented `cancelJob` from cancelling `reconcilingLibrary` jobs, and updated `recoverInterruptedJobs()` (in both `IsarDownloadJobStore` and `InMemoryDownloadJobStore`) to preserve `reconcilingLibrary` jobs whose `destinationPath` exists on disk.
- [lib/features/online/data/online_downloader.dart](file:///C:/Users/advai/.gemini/antigravity/scratch/Music-Research/Looper/lib/features/online/data/online_downloader.dart) — Added single-execution startup guard (`_startupRecoveryFuture`), `@visibleForTesting static Isar Function()? isarOverride`, `reconcilingLibrary` state transition after `.partial` rename, idempotent `_upsertSongInIsar` helper, and `_reconcileLibraryForJob` recovery path.
- [test/isar_download_job_store_test.dart](file:///C:/Users/advai/.gemini/antigravity/scratch/Music-Research/Looper/test/isar_download_job_store_test.dart) — Added 3 native Isar integration tests exercising `IsarDownloadJobStore`, `DownloadJobSchema`, close/reopen recovery, and idempotent `Song` reconciliation.

---

## 2. Startup Recovery Call Location & Execution Order

### 2.1 Execution Order
1. In `main()` (`lib/main.dart`):
   - `DbService.init()` and `LocalJsonStore.init()` run in parallel and are awaited before `runApp(...)`.
2. Inside `MyApp.build` (`lib/main.dart`), `ref.watch(dbInitializerProvider)` triggers `dbInitializerProvider`:
   - `await DbService.init();` (ensures `DbService.isar` is open)
   - `await ref.read(settingsProvider.notifier).initialization;` (ensures user settings / download directory preferences are loaded)
   - `unawaited(ref.read(downloadsProvider.notifier).recoverPersistedLosslessJobs().catchError(...));`
3. Inside `DownloadsNotifier.recoverPersistedLosslessJobs()` (`lib/features/online/data/online_downloader.dart`):
   - Guarded by `return _startupRecoveryFuture ??= _recoverPersistedLosslessJobsInternal();` so repeated or concurrent calls within the same notifier lifecycle execute recovery and `_pumpQueue()` at most once.
   - `recoverInterruptedJobs()` runs first, followed by `cleanupOrphanPartials(dir)`.
   - `reconcilingLibrary` jobs are reconciled via `_reconcileLibraryForJob(job)` without re-downloading; `queued` jobs are added to `_queue` and `_pumpQueue()` is invoked once after the loop.

### 2.2 Action Entry Points
- Verified in `lib/ui/widgets/sheets/song_options_bottom_sheet.dart`:
  - The `'Download FLAC'` action (`L555–557`) calls `ref.read(downloadsProvider.notifier).enqueueLossless(onlineSong)`.
  - The standard YouTube Music download actions (`L504–506`, `L835–837`) remain on `enqueue(...)` and were not altered.

---

## 3. Real Isar Integration Test Environment & Results

- **Environment:** Native Windows `flutter test` runtime using `libisar.dll` from the resolved `isar_community_flutter_libs` package (`.dart_tool/package_config.json`), initialized via `Isar.initializeIsarCore(libraries: {Abi.current(): libPath})` (`IsarCore using libmdbx: v0.13.8-temp-upstream-fix`).
- **Schemas Opened:** `[SongSchema, AlbumSchema, ArtistSchema, PlaylistSchema, AppSettingsSchema, PlayEventSchema, DownloadJobSchema]`.
- **Tests Executed in `test/isar_download_job_store_test.dart` (3 passed, 0 failed):**
  1. `inserts, retrieves, enforces unique jobId, and prevents duplicates` — Verifies `DownloadJobSchema` registration, `IsarDownloadJobStore.enqueueIfAbsent`, `getByJobId`, duplicate prevention, and schema-level `IsarError` on duplicate `jobId`.
  2. `enforces epoch protection, persists cancellation, and recovers across Isar close/reopen` — Verifies `epoch` CAS rejection, `cancelJob` persistence, and recovery after `await isar.close()` + `await Isar.open(...)` (`.partial` byte reconciliation for `downloading` jobs, non-resurrection of `cancelled` jobs, and preservation of `reconcilingLibrary` jobs).
  3. `reconciles verified FLAC into Isar Song idempotently without duplicating files or rows` — Verifies `DownloadsNotifier.recoverPersistedLosslessJobs()` single-execution guard, `FlacVerifier` re-verification of the existing final FLAC, idempotent Isar `Song` insertion (`1` row), `DownloadJobStatus.completed` transition, and `1` final `.flac` file on disk.

---

## 4. File / Database Consistency & Reconciliation Strategy

To handle the window where FLAC verification succeeds, `.partial` is renamed to `finalFile`, and Isar `Song` insertion fails or the process crashes:
1. Immediately after `await partialFile.rename(finalFile.path); partialFile = null;`, `_executeDownload` sets `inReconcilingLibrary = true` and persists `DownloadJobStatus.reconcilingLibrary` with `destinationPath: finalFile.path`.
2. If Isar `Song` insertion fails, `catch (e)` keeps the job in `DownloadJobStatus.reconcilingLibrary` (instead of marking `failed`) and never deletes the verified final FLAC.
3. `cancelJob` does not transition `reconcilingLibrary` or `completed` jobs to `cancelled`.
4. During `recoverInterruptedJobs()`, a `reconcilingLibrary` job whose `destinationPath` exists on disk remains in `reconcilingLibrary` (it only resets to `queued` if the final file is missing on disk).
5. `DownloadsNotifier._reconcileLibraryForJob(job)`:
   - Re-verifies `destinationPath` with `flacVerifier.verifyFile(destPath)` (preserving the FLAC verification guarantee).
   - Uses `_upsertSongInIsar(_isar, song)`, which checks `isar.songs.where().pathEqualTo(song.path).findFirst()` inside `isar.writeTxn(...)` and reuses `existing.id` if present, avoiding `Song.path` unique-index collisions and preventing duplicate rows or duplicate files.
   - Transitions the `DownloadJob` to `DownloadJobStatus.completed` only after Isar reconciliation succeeds.

---

## 5. Verification Results

1. **`flutter analyze`**: `No issues found! (ran in 4.6s)`
2. **Real Isar integration tests** (`flutter test test/isar_download_job_store_test.dart`): **3 passed, 0 failed**.
3. **All Stage 5A.1 targeted tests** (`flutter test test/download_job_store_test.dart test/isar_download_job_store_test.dart test/flac_verifier_test.dart test/open_subsonic_provider_test.dart test/recording_identifier_test.dart test/audio_source_provider_test.dart`): **78 passed, 0 failed**.
4. **Full `flutter test` suite**: **132 passed, 9 failed**.
   - Compared against the established baseline of **121 passed / 9 pre-existing failed**:
     - **+11 new passing tests** (8 in `test/download_job_store_test.dart` + 3 in `test/isar_download_job_store_test.dart`).
     - **0 new failures** introduced (all 9 failures are the pre-existing `home_skeletons_test.dart` x1, `queue_bottom_sheet_test.dart` x1, `fluid_player_horizontal_swipe_test.dart` x7).

---

## 6. Remaining Limitations
- Startup invocation in `dbInitializerProvider` is verified by static analysis and `DownloadsNotifier.recoverPersistedLosslessJobs()` unit/Isar tests; full end-to-end Android app-launch execution on an Android emulator/device was not run in this desktop test pass.
- HTTP `Range` resume, retry/backoff, `WorkManager`, and Android foreground service lifecycle remain deferred to subsequent Stage 5 steps.
