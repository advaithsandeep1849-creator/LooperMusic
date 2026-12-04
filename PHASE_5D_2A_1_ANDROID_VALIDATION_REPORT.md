# PHASE 5D.2A.1 — ANDROID POC VALIDATION & INTERRUPTED-JOB RECOVERY AUDIT

**Repository:** `C:\Users\advai\.gemini\antigravity\scratch\Music-Research\Looper`  
**Milestone:** 5D.2a.1 (Android POC Validation & Interrupted-Job Recovery Audit)  
**Scope:** Environment inspection, POC validation, interrupted-job recovery audit, and regression verification. No Stage 5D.2b production WorkManager wiring was started.

---

## 1. Environment Details (Verified)

| Check | Result |
| :--- | :--- |
| Flutter / Dart | Flutter `3.50.1` (`stable`, `C:\src\flutter`), Dart `3.14.0` |
| OS | Windows 11 (`10.0.26300.9974`) |
| Java / JDK (`java -version`) | **Not installed / not on PATH** (`java : The term 'java' is not recognized`) |
| Android SDK (`flutter doctor -v`) | **`[X] Android toolchain — Unable to locate Android SDK`** |
| SDK Env / Standard Paths | `ANDROID_HOME`, `ANDROID_SDK_ROOT`, `%LOCALAPPDATA%\Android\Sdk`, `C:\Android\Sdk`, `C:\Android` — **none exist** |
| `adb` / `flutter emulators` | `adb` not found; `Unable to find any emulator sources` |
| Connected Devices | `windows` (desktop), `chrome` (web), `edge` (web) — **no Android emulator or physical device** |

---

## 2. SDK / Device Configuration & Setup Requirements

Because no JDK, Android SDK, NDK, or emulator/device is installed in this environment, **Android compilation and on-device execution are currently impossible without installing the Android toolchain**.

Required setup to enable Android builds and POC execution:
1. **JDK 17** (required by `android/app/build.gradle.kts` `JavaVersion.VERSION_17` / `kotlin { jvmToolchain(17) }`).
2. **Android SDK** (`ANDROID_HOME` / `flutter config --android-sdk`) with:
   - `platforms;android-37` (`compileSdk = 37`, `targetSdk = 37`)
   - `build-tools` compatible with AGP `9.3.1` / Gradle `9.5.0`
   - `ndk;28.2.13676358` (`ndkVersion = "28.2.13676358"`)
   - `platform-tools` (`adb`)
3. **Target device:** Physical Android device (API 29–37, USB debugging enabled) or Android Emulator AVD image (API 29+).

---

## 3. Gradle Build Result
- **Status:** **NOT RUN / BLOCKED** — Android Gradle build (`flutter build apk` / `gradlew`) cannot execute without JDK 17 and the Android SDK (`compileSdk 37`, `ndk 28.2.13676358`).

---

## 4. Plugin Registration Findings (Static Source Inspection)
- Inspected `android/app/src/main/java/io/flutter/plugins/GeneratedPluginRegistrant.java`:
  - `IsarFlutterLibsPlugin` -> `dev.isar.isar_flutter_libs.IsarFlutterLibsPlugin` (`L59`) — matches `FlacPocWorker.kt` (`L46`).
  - `FlutterSecureStoragePlugin` -> `com.it_nomads.fluttersecurestorage.FlutterSecureStoragePlugin` (`L39`) — matches `FlacPocWorker.kt` (`L47`).
  - `path_provider_android` is not in `GeneratedPluginRegistrant.java` (registered via `DartPluginRegistrant` / `WidgetsFlutterBinding.ensureInitialized()`).
  - `metadata_god` (`third_party/metadata_god`) uses `flutter_rust_bridge 2.11.1` FFI (`MetadataGod.initialize()`).
  - Activity-dependent plugins (`FilePickerPlugin`, `MpvAudioKitPlugin`, `WebViewFlutterPlugin`, `SharePlusPlugin`, `GalPlugin`, `DisplayModePlugin`, `HomeWidgetPlugin`, etc.) are intentionally excluded from `FlacPocWorker.kt`.
- **Static Engine Sequence Verified in `FlacPocWorker.kt` & `flac_background_poc.dart`:**
  - `FlutterEngine(applicationContext)` construction, `FlutterLoader` init, `DartEntrypoint(..., "flacBackgroundPocMain")`, `MethodChannel` invocation, and `activeEngine.destroy()` all run on `Dispatchers.Main` without requiring an `Activity`.

---

## 5. Headless Flutter Execution Results
- **Status:** **NOT EXECUTED** (requires Android emulator or physical device).
- None of the 8 on-device POC scenarios (alive `MainActivity`, killed `MainActivity`, no-Activity Flutter init, Android `MetadataGod` `.so` load, `MethodChannel` roundtrip, clean `destroy()`, repeat execution) could be run.

---

## 6. Isar & MetadataGod Results
- **Isar (Desktop Host / Real Native `libisar.dll`):** **PASSED** — `claimForExecution` same-isolate concurrency, real cross-isolate `Isolate.run` concurrency against the same Isar DB directory, ineligible status rejection, due retry `+1 retryCount`, and interrupted-job recovery all passed.
- **Isar & `MetadataGod` on Android:** **NOT EXECUTED** (blocked on missing JDK / Android SDK / device).

---

## 7. Logcat Evidence
- **Status:** **NONE** (`adb` and Android devices/emulators are not present in this environment).

---

## 8. Interrupted-Job Recovery Audit (Required Design Correction Before Stage 5D.2b)

Inspection of [lib/main.dart](file:///C:/Users/advai/.gemini/antigravity/scratch/Music-Research/Looper/lib/main.dart#L30-L50), [lib/features/online/data/online_downloader.dart](file:///C:/Users/advai/.gemini/antigravity/scratch/Music-Research/Looper/lib/features/online/data/online_downloader.dart#L240-L325), and [lib/features/online/data/download_job_store.dart](file:///C:/Users/advai/.gemini/antigravity/scratch/Music-Research/Looper/lib/features/online/data/download_job_store.dart#L268-L390) confirms the current recovery design is **unsafe if connected directly to WorkManager without correction**:

1. **Invocation timing:** `recoverInterruptedJobs()` is only invoked by UI startup (`MyApp.build` -> `dbInitializerProvider` -> `DownloadsNotifier.recoverPersistedLosslessJobs()`).
2. **WorkManager starts before app-level recovery:** In a cold `WorkManager` wake, `MyApp` and `dbInitializerProvider` never run. If a previous worker crashed in `downloading`, `FlacDownloadWorker` calls `claimForExecution(jobId)` **before** `recoverInterruptedJobs()` ever runs, `claimForExecution` rejects `downloading`, and the job stays **permanently stuck in `downloading`** until the user manually opens the app.
3. **Second isolate can clobber a live worker:** Conversely, if `FlacDownloadWorker` is actively downloading in a background isolate and the user opens `MainActivity`, `dbInitializerProvider` runs `recoverInterruptedJobs()`, sees `status == downloading`, and **resets the live worker's job to `queued` and bumps `epoch`**, causing duplicate attempts and failing the live worker's next `expectedEpoch` transition.
4. **Cancellation & `reconcilingLibrary` safety:** `cancelJob()` increments `epoch` and sets `cancelled`, and `recoverInterruptedJobs()` / `claimForExecution()` never resurrect `cancelled` or `reconcilingLibrary` jobs.

### Concrete Safe Design Required Before Stage 5D.2b (No Timeouts)
1. **Persist active WorkManager worker ID (`String? activeWorkerId`)** in `DownloadJob` when `claimForExecution(jobId, workerId: workRequestUuid)` succeeds.
2. **Query WorkManager's authoritative `WorkInfo.State`** via Kotlin (`WorkManager.getWorkInfosForUniqueWork("flac:$jobId")`) before resetting any `downloading` or `verifying` job:
   - If `WorkManager` reports a `RUNNING` worker whose `id == job.activeWorkerId`, the job is **genuinely active** — do **not** reset it.
   - If `WorkManager` reports `SUCCEEDED`, `FAILED`, `CANCELLED`, or no `RUNNING` worker matching `job.activeWorkerId`, the previous worker is **provably dead** — safely reset `downloading`/`verifying` -> `queued`, clear `activeWorkerId = null`, reconcile `.partial` bytes, and increment `epoch` inside `Isar.writeTxn`.
3. **Pre-claim recovery inside `FlacDownloadWorker`:** Before calling `claimForExecution`, if `job.status` is `downloading`/`verifying` and `job.activeWorkerId != currentWorkId` and no other `RUNNING` WorkManager worker owns `job.activeWorkerId`, recover that single job (`downloading -> queued` + `.partial` byte reconciliation) and then atomically call `claimForExecution(jobId, workerId: currentWorkId)`.

---

## 9. Changes Made
- **None** (audit-only validation pass; `PHASE_5D_2A_1_ANDROID_VALIDATION_REPORT.md` created).

---

## 10. Regression Test Results (Re-run in This Pass)
- **`flutter analyze`**: `No issues found! (ran in 9.5s)`
- **Targeted Stage 5A–5D.2a Suites (`78 passed, 0 failed`):**
  - `flutter test test/download_job_store_test.dart test/isar_download_job_store_test.dart test/http_flac_resume_test.dart test/retry_policy_and_scheduler_test.dart test/open_subsonic_provider_test.dart test/flac_verifier_test.dart`
- **Full Suite (latest `flutter test -j 1` on identical codebase):** `162 passed, 9 failed` (vs `159 passed / 9 pre-existing UI failures` prior to 5D.2a: **+3 new passing tests, 0 new failures**).
- **Android Build & Device Execution:** **Not run** (JDK 17 and Android SDK missing).

---

## 11. Remaining Limitations
- Android Gradle build, `FlacPocWorker` execution, headless `MetadataGod` `.so` loading, and Android multi-isolate `Isar` execution remain unverified until JDK 17 + Android SDK (`compileSdk 37`, `ndk 28.2.13676358`) + an Android emulator/device are available.
- Stage 5D.2b must implement the `activeWorkerId` + `WorkManager` `WorkInfo.State` check before connecting `FlacDownloadWorker` to real downloads.

---

## 12. Explicit Acceptance Status

| Requirement | Status | Notes |
| :--- | :--- | :--- |
| 1. Android environment inspection | **PASSED** | Exact versions & missing JDK/Android SDK documented. |
| 2. Android Gradle POC compile & validate | **BLOCKED** | Cannot run Gradle without JDK 17 & Android SDK. |
| 3. Headless Android execution tests (1–8) | **BLOCKED** | No Android emulator or physical device available. |
| 4. Interrupted-job recovery audit | **PASSED** | Found 2 lifecycle races; concrete `activeWorkerId` + `WorkInfo` fix designed. |
| 5. Desktop / Isar / `flutter analyze` regressions | **PASSED** | `flutter analyze` clean; `78/78` targeted tests passed; `162/9` full suite (`0` new failures). |
