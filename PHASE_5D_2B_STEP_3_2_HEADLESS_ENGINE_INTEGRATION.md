# Stage 5D.2b — Step 3.2: Headless FlutterEngine & WorkManager Integration

## 1. Summary

Step 3.2 integrates the headless `FlutterEngine` with `FlacDownloadWorker` and connects it to the existing Dart FLAC download execution path while preserving Step 2.1.4 Isar ownership, Step 3.1 native lifecycle safety, and WorkManager as the sole Android execution owner.

> [!WARNING]
> **Verification Status**:
> - `flutter analyze` **Passed** (`No issues found! (ran in 4.5s)`).
> - `flutter test test/flac_background_worker_test.dart` **Compiled** cleanly, but `flutter_tester.exe` execution is **Blocked by Windows Application Control / WDAC policy**.
> - Kotlin compilation, Android Gradle tests, and Android device/emulator execution remain **Unverified** (`gradlew.bat`, `java`, `kotlinc`, `gradle` unavailable in this environment). Android execution is NOT claimed to work until tested on an Android device or emulator.

---

## 2. Command Centre & Skills Routing

- **Command Centre**: `C:\Users\advai\.gemini\antigravity\scratch\antigravity-command-centre\command-centre.mjs`
- **Registry Inspected**: `C:\Users\advai\.gemini\antigravity\scratch\youtube-learning-intelligence\SKILLS_REGISTRY.json`
- **Routing Findings**: No dedicated Kotlin concurrency, Android WorkManager, Flutter headless `FlutterEngine`, or Kotlin/JVM unit-testing skills exist in `SKILLS_REGISTRY.json`. Standard Flutter/Android engineering practices and the previously routed `code-review-and-quality` / `debugging-and-error-recovery` standards were applied.

---

## 3. Architecture & Exact Changes

### 1. Native Headless `FlutterEngine` Integration ([FlacDownloadWorker.kt](file:///C:/Users/advai/.gemini/antigravity/scratch/Music-Research/Looper/android/app/src/main/kotlin/com/looper/music/flac/FlacDownloadWorker.kt))
- Added `FlacDownloadWorker.enqueue(context, jobId)` using `ExistingWorkPolicy.KEEP` and `NetworkType.CONNECTED` constraints.
- Implemented `HeadlessFlacExecutionDelegate` (implementing `FlacWorkerCoordinator.ExecutionDelegate`) without adding Android framework dependencies to `FlacWorkerCoordinator.kt`:
  - **Selective Plugin Registration**: Registers only `IsarFlutterLibsPlugin()`, `FlutterSecureStoragePlugin()`, and `PathProviderPlugin()`, avoiding Activity-dependent plugins (`mpv_audio_kit`, `webview_flutter`, `file_picker`, etc.).
  - Attaches `FlacRuntimeBridge(app)` on `com.looper.music/flac_runtime` to the headless engine's `binaryMessenger`.
  - Boots Dart entrypoint `flacBackgroundMain` via `FlutterLoader` and invokes `executeJob` on `com.looper.music/flac_worker` with `(jobId, workerId, processInstanceId)`.
  - `awaitQuiescence`, `shutdownHttpClient`, and `flushAndCloseSink` coordinate with `CancellationSignalRegistry.isQuiescenceConfirmed` and Dart's `awaitQuiescence` channel call.
  - `destroyEngine()` idempotently destroys the headless `FlutterEngine` on `Dispatchers.Main`.

### 2. Native Runtime Bridge ([FlacRuntimeBridge.kt](file:///C:/Users/advai/.gemini/antigravity/scratch/Music-Research/Looper/android/app/src/main/kotlin/com/looper/music/flac/FlacRuntimeBridge.kt))
- Added `enqueueFlacWork(jobId)` and `cancelFlacWork(jobId)` handlers on `com.looper.music/flac_runtime` so the UI isolate delegates Android FLAC execution and cancellation to WorkManager.

### 3. Headless Dart Worker & Sole Android Owner Enforcement ([flac_background_worker.dart](file:///C:/Users/advai/.gemini/antigravity/scratch/Music-Research/Looper/lib/features/online/data/flac_background_worker.dart), [main.dart](file:///C:/Users/advai/.gemini/antigravity/scratch/Music-Research/Looper/lib/main.dart), [online_downloader.dart](file:///C:/Users/advai/.gemini/antigravity/scratch/Music-Research/Looper/lib/features/online/data/online_downloader.dart))
- Added `@pragma('vm:entry-point') flacBackgroundMain()` (exported in `lib/main.dart`) initializing `DbService`, `MetadataGod`, and `MethodChannel('com.looper.music/flac_worker')`.
- Implemented `FlacBackgroundExecutor` connecting to:
  - `DownloadJobStore.claimForExecution` (epoch & worker/process ownership)
  - `OpenSubsonicProvider.resolveMatch` & `downloadResumable`
  - `FlacVerifier.verifyFile`
  - `DownloadJobStore.reserveDestination`, `FlacRuntimeClient.renamePartialToFinalNoOverwrite` (native `JobFileExecutor`), and `DownloadJobStore.completeLibraryReconciliation`
  - `TransferQuiescenceSession` + `FlacRuntimeClient.acknowledgeQuiescence` + `DownloadJobStore.scheduleRetryHandoff` / `finalizeCancellationCleanup`
- Updated `DownloadsNotifier.enqueueLossless` and `recoverPersistedLosslessJobs` in `online_downloader.dart` so on `Platform.isAndroid` (when `jobStoreOverride == null`), FLAC jobs are enqueued to WorkManager via `enqueueFlacWork(jobId)` instead of executing in the UI isolate. Desktop and the YouTube Music downloader remain untouched.

---

## 4. Files Created & Modified

- Created [flac_background_worker.dart](file:///C:/Users/advai/.gemini/antigravity/scratch/Music-Research/Looper/lib/features/online/data/flac_background_worker.dart)
- Created [flac_background_worker_test.dart](file:///C:/Users/advai/.gemini/antigravity/scratch/Music-Research/Looper/test/flac_background_worker_test.dart)
- Modified [main.dart](file:///C:/Users/advai/.gemini/antigravity/scratch/Music-Research/Looper/lib/main.dart)
- Modified [online_downloader.dart](file:///C:/Users/advai/.gemini/antigravity/scratch/Music-Research/Looper/lib/features/online/data/online_downloader.dart)
- Modified [FlacDownloadWorker.kt](file:///C:/Users/advai/.gemini/antigravity/scratch/Music-Research/Looper/android/app/src/main/kotlin/com/looper/music/flac/FlacDownloadWorker.kt)
- Modified [FlacRuntimeBridge.kt](file:///C:/Users/advai/.gemini/antigravity/scratch/Music-Research/Looper/android/app/src/main/kotlin/com/looper/music/flac/FlacRuntimeBridge.kt)

---

## 5. Verification Results

| Check | Outcome | Details |
| :--- | :--- | :--- |
| `flutter analyze` | **Passed** | `No issues found! (ran in 4.5s)` |
| `flutter test test/flac_background_worker_test.dart` | **Blocked by host policy** | Compiled `.dill` cleanly; `flutter_tester.exe` blocked by Windows Application Control (WDAC) |
| Kotlin compilation & Gradle tests | **Unverified** | `gradlew.bat` missing; `java`, `kotlinc`, `gradle` unavailable |
| Android device / emulator execution | **Unverified** | No Android device/emulator or SDK tooling in this environment |
