# Stage 5D.2b — Step 3.2: Final Integration Review & Corrections

## 1. Summary

This source-level integration review audited all four Step 3.2 areas across the actual modified Kotlin and Dart source files, fixed the concrete integration defects discovered during the review, and verified static analysis.

> [!WARNING]
> **Source-Level Verification vs. Android Runtime Testing**:
> All findings and fixes below are verified at the **source-code and static-analysis level** (`flutter analyze` passed with 0 issues). **Actual Android runtime execution** (headless `FlutterEngine` boot, WorkManager scheduling, Isar/MetadataGod in a background worker, and `flutter_tester.exe` test execution) remains **unverified** due to missing Android/JVM tooling (`gradlew.bat`, `java`, `kotlinc`, `gradle`) and Windows Application Control (WDAC) blocking `flutter_tester.exe`.

---

## 2. Command Centre & Skills Used

- **Command Centre**: `C:\Users\advai\.gemini\antigravity\scratch\antigravity-command-centre\command-centre.mjs`
- **Registry Inspected**: `C:\Users\advai\.gemini\antigravity\scratch\youtube-learning-intelligence\SKILLS_REGISTRY.json`
- **Roles & Skills**:
  - **Headless & Ownership Auditor** (`research` subagent, `code-review-and-quality`): Audited Areas 1 & 2.
  - **Cancellation & Result Auditor** (`research` subagent, `debugging-and-error-recovery` + `code-review-and-quality`): Audited Areas 3 & 4.
  - **Implementation Owner** (main agent): Fixed all concrete defects identified by both auditors.

---

## 3. Defects Found & Fixed by Review Area

### Area 1: Headless Entrypoint
- **Defect**: `FlacDownloadWorker` invoked `executeJob` immediately after `executeDartEntrypoint`, racing with `flacBackgroundMain()`'s `await DbService.init()` and `MetadataGod.initialize()` before `workerChannel.setMethodCallHandler(...)` was registered.
  - **Fix**: Added a `workerReady` handshake (`CompletableDeferred<Unit>` in `FlacDownloadWorker.kt` awaited with a `15_000L` ms timeout before `executeJob`; `flacBackgroundMain()` invokes `workerReady` only after `DbService.init()`, `MetadataGod.initialize()`, and `setMethodCallHandler` complete).
- **Verified OK**:
  - `flacBackgroundMain` has `@pragma('vm:entry-point')` and is exported from `lib/main.dart`.
  - `FlacDownloadWorker` registers only `IsarFlutterLibsPlugin`, `FlutterSecureStoragePlugin`, and `PathProviderPlugin`, attaches `FlacRuntimeBridge`, and destroys the engine only in `FlacWorkerCoordinator.cleanupIdempotent` step 4 after quiescence/HTTP/sink cleanup.

### Area 2: Single Execution Owner
- **Defect**: `_scheduleRetryTimer` in `online_downloader.dart` pushed due/staggered retries into the UI isolate's `_queue` / `_pumpQueue()` on Android instead of WorkManager; `DownloadsNotifier.cancel` did not call `cancelFlacWork(id)` on Android.
  - **Fix**: `_scheduleRetryTimer` now delegates to `enqueueFlacWork(id)` when `Platform.isAndroid && jobStoreOverride == null`, and `cancel(id)` calls `cancelFlacWork(id)` after `_jobStore.cancelJob(id)`.
- **Verified OK**:
  - Desktop FLAC execution and YouTube Music downloading (`enqueue`, non-lossless `_executeDownload`) are unchanged.

### Area 3: Cancellation and Ownership
- **Defects**:
  1. `_activeSession` in `FlacBackgroundExecutor` was never assigned, causing `awaitQuiescence` to return `true` without acknowledging quiescence to `CancellationSignalRegistry`, and causing `scheduleRetryHandoff` to never run.
  2. `CancellationSignalRegistry` held `claimEpoch = 0` while Isar's `claimed.claimEpoch` was `>= 2`.
  3. `OpenSubsonicClient.streamTrack` deleted `.partial` on cancellation when `baseOffset == 0`, breaking WorkManager interruption partial preservation.
  4. User cancellation in `_handleStop` did not delete `.partial` on disk via `deletePartialIfSafe`.
  5. `FlacBackgroundExecutor` passed `isPoisoned => false` and returned `'cancelled'` on rejected claims or failed `transitionState` without quiescence/cleanup.
  - **Fixes**:
    1. Added `_inFlightTransfer` (`Completer<void>`) + `_quiesceTransfer` producing a verified `TransferQuiescenceProof` after `streamTrack`'s `finally { await sink.close(); }` completes, and calling `runtimeClient.acknowledgeQuiescence(...)`.
    2. Added `CancellationSignalRegistry.updateClaimEpoch` + `FlacRuntimeBridge` `"updateClaimEpoch"` + `FlacRuntimeClient.updateClaimEpoch`, called immediately after `claimForExecution`.
    3. Added `preservePartialOnCancel = true` support to `OpenSubsonicClient.streamTrack` and `OpenSubsonicProvider.downloadResumable` (default `false` for all existing callers) so WorkManager interruption preserves `.partial` even when `baseOffset == 0`.
    4. Added `deletePartialIfSafe` to `FlacRuntimeClient` and called it in `_handleStop` only when `latest?.status == DownloadJobStatus.cancelled`.
    5. Added pre-claim `runtimeClient.isJobPoisoned(jobId)` check, returned `'claim_rejected'` (mapped to `Failure` unless stopped) when `claimForExecution` returns `null`, and routed failed `transitionState` through `_handleStop`.
    6. Bounded `HeadlessFlacExecutionDelegate.awaitQuiescence` with `withTimeoutOrNull(4_500L)`.

### Area 4: Result and Failure Propagation
- **Defects**:
  1. `FlacBackgroundExecutor` ignored the `bool` return value of `completeLibraryReconciliation`.
  2. Failed `reserveDestination` / `renamePartialToFinalNoOverwrite` left the job in `verifying` / `reconciling_library` with active ownership.
  3. Transient errors could not reach `scheduleRetryHandoff` because `_activeSession` was `null`.
  - **Fixes**:
    1. Checked `reconciled == true` before returning `{'status': 'success'}`.
    2. Transitioned to `DownloadJobStatus.failed` with `clearOwnership: true` on `reserveDestination` / `renamePartialToFinalNoOverwrite` failure.
    3. Wired `_quiesceTransfer` into `scheduleRetryHandoff` for transient errors (`FailureClassifier.classify(e).isTransient`).

---

## 4. Files Modified

- [FlacDownloadWorker.kt](file:///C:/Users/advai/.gemini/antigravity/scratch/Music-Research/Looper/android/app/src/main/kotlin/com/looper/music/flac/FlacDownloadWorker.kt)
- [FlacRuntimeBridge.kt](file:///C:/Users/advai/.gemini/antigravity/scratch/Music-Research/Looper/android/app/src/main/kotlin/com/looper/music/flac/FlacRuntimeBridge.kt)
- [CancellationSignalRegistry.kt](file:///C:/Users/advai/.gemini/antigravity/scratch/Music-Research/Looper/android/app/src/main/kotlin/com/looper/music/flac/CancellationSignalRegistry.kt)
- [flac_background_worker.dart](file:///C:/Users/advai/.gemini/antigravity/scratch/Music-Research/Looper/lib/features/online/data/flac_background_worker.dart)
- [online_downloader.dart](file:///C:/Users/advai/.gemini/antigravity/scratch/Music-Research/Looper/lib/features/online/data/online_downloader.dart)
- [open_subsonic_client.dart](file:///C:/Users/advai/.gemini/antigravity/scratch/Music-Research/Looper/lib/features/online/data/open_subsonic_client.dart)
- [open_subsonic_provider.dart](file:///C:/Users/advai/.gemini/antigravity/scratch/Music-Research/Looper/lib/features/online/data/open_subsonic_provider.dart)
- [flac_background_worker_test.dart](file:///C:/Users/advai/.gemini/antigravity/scratch/Music-Research/Looper/test/flac_background_worker_test.dart)

---

## 5. Verification Results

| Check | Outcome | Details |
| :--- | :--- | :--- |
| `flutter analyze` | **Passed** | `No issues found! (ran in 5.4s)` |
| `flutter test test/flac_background_worker_test.dart` | **Blocked by host policy** | Compiled `.dill` cleanly; `flutter_tester.exe` blocked by Windows Application Control (WDAC) |
| Kotlin/Android build & Gradle tests | **Unverified** | `gradlew.bat` missing; `java`, `kotlinc`, `gradle` unavailable |
| Android device / emulator runtime | **Unverified** | Not tested on an Android device or emulator |

Stopping at the Step 3.2 boundary. Do not begin Step 3.3 until this review is approved.
