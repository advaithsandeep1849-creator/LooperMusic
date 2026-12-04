# STAGE 5A.2 — FINAL CRASH-CONSISTENCY AUDIT & CORRECTION REPORT

**Repository:** `C:\Users\advai\.gemini\antigravity\scratch\Music-Research\Looper`  
**Milestone:** 5A.2 (Final Crash-Consistency Audit & Correction)  
**Scope:** Stage 5A.2 only. No HTTP `Range` resume, network retry/backoff, `WorkManager`, or Android foreground service changes were implemented, and the existing YouTube Music AAC/Opus lifecycle remains unchanged.

---

## 1. Exact List of Changed Files
- [lib/features/online/data/download_job_store.dart](file:///C:/Users/advai/.gemini/antigravity/scratch/Music-Research/Looper/lib/features/online/data/download_job_store.dart)
  - Updated `recoverInterruptedJobs()` (both `IsarDownloadJobStore` and `InMemoryDownloadJobStore`) to check both `destinationPath` and `partialPath` when `status == DownloadJobStatus.reconcilingLibrary` (preserving `partialPath` + `destinationPath` if `partialPath` exists and `destinationPath` does not yet exist).
  - Updated `IsarDownloadJobStore.cleanupOrphanPartials()` to also protect `.partial` files owned by `DownloadJobStatus.reconcilingLibrary` jobs so verified `.partial` files awaiting rename are never deleted during startup cleanup.
- [lib/features/online/data/online_downloader.dart](file:///C:/Users/advai/.gemini/antigravity/scratch/Music-Research/Looper/lib/features/online/data/online_downloader.dart)
  - Updated `_executeDownload()` to persist write-ahead `DownloadJobStatus.reconcilingLibrary` (recording both `partialPath` and `destinationPath`) **before** calling `partialFile.rename(finalFile.path)`, and added an explicit `await finalFile.exists()` guard before renaming.
  - Updated `_executeDownload()` `finally` cleanup to preserve `partialFile` if `inReconcilingLibrary` is already `true`.
  - Strengthened `_reconcileLibraryForJob(DownloadJob job)` to handle missing files, corrupt/invalid FLACs, `FileSystemException` read/permission errors, `partialPath -> destinationPath` completion after pre-rename crash, and temporary Isar failures without deleting verified final FLACs or silently leaving jobs stuck.
  - Updated `recoverPersistedLosslessJobs()` so concurrent callers share the in-flight `Future`, while a thrown error or transient reconciliation failure (`_lastRecoveryHadTransientFailure`) clears `_startupRecoveryFuture` upon settlement so a subsequent call in the same notifier lifecycle can safely retry.
  - Added `@visibleForTesting static Future<void> Function(Isar isar, Song song)? upsertSongOverride;` for deterministic transient Isar failure testing.
- [test/isar_download_job_store_test.dart](file:///C:/Users/advai/.gemini/antigravity/scratch/Music-Research/Looper/test/isar_download_job_store_test.dart)
  - Added 7 new Stage 5A.2 crash-consistency tests (10 real Isar integration tests total in the file) covering all 8 required scenarios.

---

## 2. Revised Crash-Consistency Protocol

1. **Verification before intent:** `FlacVerifier.verifyFile(partialFile.path)` must succeed before any finalization step begins.
2. **Write-ahead reconciliation intent (`reconciling_library`) BEFORE rename:**
   - `_executeDownload` persists `DownloadJobStatus.reconcilingLibrary` with **both** `partialPath: partialFile.path` and `destinationPath: finalFile.path` via `transitionLossless(...)` **before** calling `partialFile.rename(finalFile.path)`.
   - If the job was cancelled or superseded (epoch mismatch), `transitionLossless` returns `false` and the rename never occurs.
3. **Non-destructive rename:**
   - Before renaming, `_executeDownload` checks `if (await finalFile.exists())` and refuses to blindly overwrite an unexpected existing file.
4. **Metadata & Isar `Song` upsert:**
   - `MetadataGod.writeMetadata(...)` runs (non-fatal on tag-write error).
   - `_performSongUpsert(_isar, newSong)` checks `isar.songs.where().pathEqualTo(song.path).findFirst()` inside `isar.writeTxn(...)` and reuses `existing.id` if present, making `Song` insertion idempotent.
5. **Completion:**
   - `DownloadJobStatus.completed` is persisted **only after** `_performSongUpsert` succeeds.
6. **Startup recovery retry safety:**
   - Concurrent `recoverPersistedLosslessJobs()` calls share the same in-flight `Future` (`_startupRecoveryFuture`).
   - If `_recoverPersistedLosslessJobsInternal()` throws or `_reconcileLibraryForJob` reports a transient filesystem/Isar failure (`_lastRecoveryHadTransientFailure = true`), `_startupRecoveryFuture` is cleared when the `Future` settles so a subsequent `recoverPersistedLosslessJobs()` call can safely retry.

---

## 3. Crash-Point Recovery Table

| Crash / Failure Point | Persisted `DownloadJob` State | Filesystem State | Recovery / Reconciliation Action |
| :--- | :--- | :--- | :--- |
| Crash during download or verification | `downloading` / `verifying` with `partialPath` | `.partial` exists (or missing); no final `.flac` | `recoverInterruptedJobs()` reconciles `downloadedBytes` to `.partial` file length (or `0` if missing), resets status to `queued`, and re-queues for download. |
| Crash **after** `reconciling_library` intent persisted, **before** rename | `reconciling_library` with `partialPath` + `destinationPath` | `.partial` exists; `destinationPath` does not exist | `cleanupOrphanPartials` protects `.partial`. `_reconcileLibraryForJob` verifies `.partial` via `FlacVerifier`, checks `destinationPath` does not exist, renames `.partial -> destinationPath`, upserts `Song`, and marks `completed` (no re-download). |
| Crash **immediately after** rename, **before** next DB update | `reconciling_library` with `partialPath` + `destinationPath` | `.partial` missing; `destinationPath` exists | `recoverInterruptedJobs()` clears `partialPath` and keeps `reconciling_library`. `_reconcileLibraryForJob` verifies `destinationPath` via `FlacVerifier`, upserts `Song`, and marks `completed` (no re-download, no duplicate file). |
| Crash **after** `Song` insertion, **before** `completed` update | `reconciling_library` with `destinationPath`; `Song` row exists in Isar | `destinationPath` exists | `_reconcileLibraryForJob` verifies `destinationPath`, idempotently updates existing `Song` row by `path` (still 1 row), and marks `completed`. |
| Corrupt / invalid FLAC at `destinationPath` or `partialPath` | `reconciling_library` | File exists but fails `FlacVerifier` | Marked `failed` with reason; **not** inserted into Isar `Song` library; final file is not deleted. |
| Missing both `partialPath` and `destinationPath` | `reconciling_library` | Neither file exists | `recoverInterruptedJobs()` resets to `queued` (`0` bytes) if missing on disk at scan time; if deleted mid-reconciliation, `_reconcileLibraryForJob` marks `failed` to prevent loops. |
| File read/permission error (`FileSystemException`) or temporary Isar failure | `reconciling_library` | Verified file exists on disk | Verified FLAC is **never deleted**; job remains in `reconciling_library` with `failureReason`; `_startupRecoveryFuture` clears so next recovery call retries idempotently. |
| Completed or cancelled job | `completed` or `cancelled` | Final `.flac` (if completed) | Never returned by `recoverInterruptedJobs()` and never resurrected. |

---

## 4. Test Names & Actual Test Results

### 4.1 `flutter analyze`
- Result: `No issues found! (ran in 5.3s)`

### 4.2 Real Isar Integration & Crash-Consistency Tests (`test/isar_download_job_store_test.dart`)
- Environment: Native Windows `flutter test` with `libisar.dll` (`IsarCore using libmdbx: v0.13.8-temp-upstream-fix`), opening `[SongSchema, AlbumSchema, ArtistSchema, PlaylistSchema, AppSettingsSchema, PlayEventSchema, DownloadJobSchema]`.
- Result: **10 passed, 0 failed** (`00:00 +10: All tests passed!`):
  1. `Real IsarDownloadJobStore integration inserts, retrieves, enforces unique jobId, and prevents duplicates`
  2. `Real IsarDownloadJobStore integration enforces epoch protection, persists cancellation, and recovers across Isar close/reopen`
  3. `Real IsarDownloadJobStore integration reconciles verified FLAC into Isar Song idempotently without duplicating files or rows`
  4. `Stage 5A.2 Crash-Consistency & Reconciliation 1. crash after reconciliation intent is persisted but before rename completes cleanly`
  5. `Stage 5A.2 Crash-Consistency & Reconciliation 2 & 4. crash immediately after rename recovers existing final FLAC without re-downloading`
  6. `Stage 5A.2 Crash-Consistency & Reconciliation 3. crash after Song insertion but before job completion is idempotent`
  7. `Stage 5A.2 Crash-Consistency & Reconciliation 5. corrupt final FLAC is not inserted into library and job fails cleanly`
  8. `Stage 5A.2 Crash-Consistency & Reconciliation 6. temporary Isar failure preserves verified FLAC and can be retried`
  9. `Stage 5A.2 Crash-Consistency & Reconciliation 7. concurrent startup recovery calls execute recovery exactly once`
  10. `Stage 5A.2 Crash-Consistency & Reconciliation 8. existing completed and cancelled jobs are never resurrected`

### 4.3 Full Test Suite (`flutter test`)
- Result: **139 passed, 9 failed** (`00:46 +139 -9: Some tests failed.`)
- Comparison to established baseline (**121 passed / 9 pre-existing failures**):
  - **+18 new passing tests** (8 in `test/download_job_store_test.dart` + 10 in `test/isar_download_job_store_test.dart`).
  - **0 new failures** introduced (all 9 failures are the pre-existing `home_skeletons_test.dart` x1, `queue_bottom_sheet_test.dart` x1, `fluid_player_horizontal_swipe_test.dart` x7).

---

## 5. Remaining Limitations
- Startup recovery and crash-point scenarios were verified in native Windows `flutter test` with real Isar and real `FlacVerifier` execution; live Android emulator/device kill-process testing has not yet been run.
- HTTP `Range` resume, network retry/backoff, `WorkManager`, and Android foreground service execution remain out of scope for Stage 5A.2 and deferred to Stage 5B+.
