# PHASE 5D.2A IMPLEMENTATION REPORT — Headless Flutter POC + Atomic Job Claim

**Repository:** `C:\Users\advai\.gemini\antigravity\scratch\Music-Research\Looper`  
**Milestone:** 5D.2a (Headless Flutter POC + Atomic Job Claim)  
**Scope:** Stage 5D.2a only. Production `FlacDownloadWorker`, WorkManager queue wiring, YouTube Music changes, and foreground services were **not** implemented.

---

## 1. Files Changed / Added & Why
- [lib/features/online/data/download_job_store.dart](file:///C:/Users/advai/.gemini/antigravity/scratch/Music-Research/Looper/lib/features/online/data/download_job_store.dart) — Added `claimForExecution(String jobId, {DateTime? now})` to `DownloadJobStore`, `IsarDownloadJobStore`, and `InMemoryDownloadJobStore`.
- [lib/features/online/data/flac_background_poc.dart](file:///C:/Users/advai/.gemini/antigravity/scratch/Music-Research/Looper/lib/features/online/data/flac_background_poc.dart) — Added `@pragma('vm:entry-point') flacBackgroundPocMain()` headless Dart entrypoint for the `FlacPocWorker` POC (`DbService.init()`, `MetadataGod.initialize()`, and `IsarDownloadJobStore.getByJobId`).
- [android/app/src/main/kotlin/com/looper/music/FlacPocWorker.kt](file:///C:/Users/advai/.gemini/antigravity/scratch/Music-Research/Looper/android/app/src/main/kotlin/com/looper/music/FlacPocWorker.kt) — Added minimal Android `CoroutineWorker` that boots a headless `FlutterEngine` on `Dispatchers.Main`, selectively registers plugins, invokes `runPoc` via `MethodChannel`, and destroys the engine cleanly.
- [android/app/build.gradle.kts](file:///C:/Users/advai/.gemini/antigravity/scratch/Music-Research/Looper/android/app/build.gradle.kts) — Added `implementation("androidx.work:work-runtime-ktx:2.10.0")` strictly for `FlacPocWorker`.
- [test/isar_download_job_store_test.dart](file:///C:/Users/advai/.gemini/antigravity/scratch/Music-Research/Looper/test/isar_download_job_store_test.dart) — Updated `_CountingJobStore` and added 3 Stage 5D.2a tests covering same-isolate + cross-isolate Isar `claimForExecution` concurrency, ineligible status rejection, due retry `+1 retryCount`, and interrupted-job recovery.

---

## 2. Atomic Claim Implementation (`claimForExecution`)

In `IsarDownloadJobStore.claimForExecution(String jobId, {DateTime? now})`:
1. Executes read, eligibility check, and mutation inside a single `Isar.writeTxn(...)`.
2. Permits a claim **only** when:
   - `job.status == DownloadJobStatus.queued`, **or**
   - `job.status == DownloadJobStatus.retrying` and `(job.nextRetryAt == null || !job.nextRetryAt!.isAfter(effectiveNow))`.
3. Rejects (`returns null`) without mutating the record for `downloading`, `verifying`, `reconcilingLibrary`, `completed`, `failed`, `cancelled`, or `retrying` with a future `nextRetryAt`.
4. On successful claim: sets `status = DownloadJobStatus.downloading`, increments `epoch`, clears `nextRetryAt = null`, updates `updatedAt`, and increments `retryCount` **only** when claiming a previously `retrying` job.

---

## 3. Interrupted-Job Recovery Design & Documented Limitation

- `recoverInterruptedJobs()` continues to reset `downloading` and `verifying` jobs to `queued`, reconcile `downloadedBytes` against `.partial` file length on disk, preserve `.partial` files and Stage 5B metadata (`etag`, `lastModified`, `expectedBytes`), never resurrect `cancelled`/`completed`/`failed`, and preserve `reconcilingLibrary` crash consistency.
- **Documented Limitation (Active vs. Stale `downloading`):** `recoverInterruptedJobs()` is safe when called once at application startup (before any background worker is started by the new process). However, if a second isolate/worker were to call `recoverInterruptedJobs()` while another worker in the same process is actively downloading, `DownloadJob` alone does not distinguish an active worker in another isolate from a killed process's stale `downloading` record. Rather than adding an unsafe timeout-based reset, Stage 5D.2b should gate mid-process recovery by checking `WorkManager.getWorkInfosForUniqueWork` (or an in-process active-claim registry) before resetting `downloading` outside startup.

---

## 4. Headless Flutter Engine Initialization Sequence & Selective Plugin Registration

In `FlacPocWorker.kt`:
1. Switches to `Dispatchers.Main` (`withContext(Dispatchers.Main)`) to construct `FlutterEngine(applicationContext)` (no `Activity` context).
2. **Selective plugin registration** (intentionally **not** calling `GeneratedPluginRegistrant.registerWith(engine)`):
   - Registers `IsarFlutterLibsPlugin()` (`dev.isar.isar_flutter_libs.IsarFlutterLibsPlugin`)
   - Registers `FlutterSecureStoragePlugin()` (`com.it_nomads.fluttersecurestorage.FlutterSecureStoragePlugin`)
   - Omits Activity-dependent/playback plugins (`MpvAudioKitPlugin`, `FilePickerPlugin`, `WebViewFlutterPlugin`, `SharePlusPlugin`, `GalPlugin`, `DisplayModePlugin`, `HomeWidgetPlugin`, etc.).
   - Note: `path_provider_android` and `metadata_god` (`flutter_rust_bridge` FFI) initialize via `WidgetsFlutterBinding.ensureInitialized()` / `DartPluginRegistrant` + `dart:ffi`.
3. Ensures `FlutterLoader` is initialized and executes `DartEntrypoint(loader.findAppBundlePath(), "flacBackgroundPocMain")`.
4. Invokes `MethodChannel("com.looper.music/flac_poc").invokeMethod("runPoc", {"jobId": jobId})` with a 30s timeout.
5. In `finally`, destroys the engine on `Dispatchers.Main` (`activeEngine.destroy()`).

---

## 5. Isar & MetadataGod Results

- **Real Isar Multi-Isolate Concurrency (Executed & Passed on Windows Host):**
  - Verified via `Isolate.run` opening a second `Isar` instance on the exact same database directory concurrently with the main isolate (`test/isar_download_job_store_test.dart`): out of concurrent `claimForExecution` calls across two isolates, **exactly 1 winner** succeeded.
- **Android `DbService.init()` + `MetadataGod.initialize()` Headless Execution (Not Executed):**
  - Implemented in `flac_background_poc.dart` and `FlacPocWorker.kt`, **not yet executed on Android** due to missing Android SDK/emulator (see Section 6).

---

## 6. Android Test Environment & Evidence Classification

- **Environment check:** `adb devices` -> `'adb' is not recognized`; `flutter emulators` -> `Unable to find any emulator sources`; `Test-Path "$env:LOCALAPPDATA\Android\Sdk\platform-tools\adb.exe"` -> `False`. No Android SDK, emulator, or physical Android device is present in this environment.
- **Test Classification:**
  - **Automated unit & real-Isar integration tests (Executed & Passed):**
    - `flutter analyze`: `No issues found! (ran in 7.0s)`
    - Stage 5D.2a targeted suite (`test/download_job_store_test.dart`, `test/isar_download_job_store_test.dart`, `test/http_flac_resume_test.dart`, `test/retry_policy_and_scheduler_test.dart`, `test/open_subsonic_provider_test.dart`, `test/flac_verifier_test.dart`): **78 passed, 0 failed** (`00:03 +78: All tests passed!`).
    - Full `flutter test -j 1` suite: **162 passed, 9 failed** (`01:09 +162 -9`). Compared against baseline (**159 passed / 9 pre-existing UI failures**): **+3 new passing tests**, **0 new failures**.
  - **Instrumented Android tests / Emulator tests / Physical-device tests (NOT PERFORMED):**
    - `FlacPocWorker` Gradle compilation, `WorkManager` scheduling, headless `FlutterEngine` startup/shutdown, `MetadataGod` Android `.so` loading, and process-killed `MainActivity` + worker tests have **not** been executed because no Android SDK/emulator/device is available here.

---

## 7. Regressions, Unresolved Issues & Acceptance Criteria Status

- **Regressions:** None (`0` new test failures; `flutter analyze` clean).
- **Acceptance Criteria Statement:**
  - **Part A (Atomic execution claim):** **PASSED** (implemented and verified with same-isolate and cross-isolate real Isar tests).
  - **Part B (Interrupted-job recovery):** **PASSED** (verified with stale `downloading` recovery test; active-vs-stale worker limitation documented).
  - **Part C & Part D (Headless Flutter POC & Android execution):** **PARTIAL / BLOCKED ON ENVIRONMENT** — code is implemented (`FlacPocWorker.kt`, `flac_background_poc.dart`, `work-runtime-ktx:2.10.0`), but Android compilation and device/emulator execution **did not pass because they could not be run** without an Android SDK/emulator/device.
