# LOOPER — PHASE 2: ANDROID BUILD & TEST VALIDATION REPORT

**Date:** 2026-12-04  
**Repository:** `C:\Users\advai\.gemini\antigravity\scratch\Music-Research\Looper`  
**Branch / Base Commit:** `flac-integration` at `4365753`  
**External Backup:** `C:\Users\advai\.gemini\antigravity\scratch\Looper_backup_20261202\`  
**Command Centre Routed Skills:** `debugging-and-error-recovery`, `test-driven-development`, `security-and-hardening`

---

## 1. Exact Toolchain Versions

| Component | Version |
|---|---|
| Flutter / Dart | `3.50.1` (`stable`) / `3.14.0` |
| JDK | Eclipse Temurin `17.0.21.1+2` (`OpenJDK 17.0.21.1`) |
| Gradle / Wrapper | `9.5.0` (Kotlin `2.3.20`, Groovy `4.0.29`) |
| AGP / Kotlin Gradle Plugin | `9.3.1` / `2.4.20` (`settings.gradle.kts`) |
| Android SDK | `platforms;android-37.0`, `build-tools;37.0.0`, `platform-tools` (`adb 37.0.3-16887417`), `ndk;28.2.13676358`, `cmake;3.22.1` (auto-installed by Gradle alongside `platforms;android-36` & `build-tools;36.0.0` for plugin builds) |

---

## 2. Android Build Command & Result

- **Static analysis (`flutter analyze`):** Passed — `No issues found! (ran in 10.2s)` (re-run after final Kotlin edits).
- **APK build (`flutter build apk --flavor github --debug`):** Passed — `√ Built build\app\outputs\flutter-apk\app-github-debug.apk` (`83.0s`, exit code `0`, re-run after final Kotlin edits; prior APK inspection showed `166,669,214` bytes).
- **Important native build caveat (`metadata_god` / `cargokit`):** During `assembleGithubDebug`, `cargokit` logged `SEVERE: rustup not found in PATH` and skipped compiling `metadata_god`'s Rust native library (the inspected APK had no `*metadata_god*.so` entries). `flutter build` still exited `0`, but `metadata_god` tag reading/writing on a real Android device requires `rustup` + Android Rust targets (or prebuilt `.so` binaries).

---

## 3. Test Commands, Pass/Fail Counts & Skipped Tests

### 3.1 Android Gradle Unit Tests (`android/app/src/test/`)
- **Command:** `.\gradlew.bat testGithubDebugUnitTest --tests "com.looper.music.flac.FlacWorkerCoordinatorTest" --console=plain` (run after final Kotlin edits)
- **Result:** **35 passed, 0 failed, 0 skipped, 0 errors** (`TEST-com.looper.music.flac.FlacWorkerCoordinatorTest.xml`, `0.621s`).
- Covers WorkManager coordinator locking, active-worker exclusivity, cancellation vs interruption stop-kind separation, transfer quiescence, poison-on-uncertainty, idempotent cleanup, `CleanupRetryOwner` atomic registration/identity-safe removal/shutdown safety, and retry blocking.

### 3.2 Flutter / Dart Test Suite (`test/`, 18 test files)
- **Command:** `flutter test --reporter expanded`
- **Result:** **187 passed, 9 failed, 0 skipped** (WDAC did **not** block `flutter_tester.exe` in this run).
- **All FLAC / OpenSubsonic / Isar / Regression tests passed (0 failures)** across:
  - `audio_source_provider_test.dart`
  - `open_subsonic_provider_test.dart`
  - `recording_identifier_test.dart`
  - `flac_verifier_test.dart` (container, STREAMINFO, CRC-8/CRC-16, PCM MD5, FFmpeg cross-validation)
  - `download_job_store_test.dart`
  - `isar_download_job_store_test.dart`
  - `isar_ownership_and_reservation_test.dart`
  - `http_flac_resume_test.dart`
  - `retry_policy_and_scheduler_test.dart`
  - `flac_background_worker_test.dart`
  - `playback_notifier_shuffle_upcoming_test.dart`
- **9 failures occurred only in 3 upstream UI widget test files:**
  1. `test/home_skeletons_test.dart` (`1` failure): `OfflineCardRowSkeleton builds matching album card dimensions (120x120)` — `Expected: true, Actual: <false>` at line 44.
  2. `test/queue_bottom_sheet_test.dart` (`1` failure): `QueueBottomSheet switches between Next and Related tabs and interacts with related songs` — `Found 0 widgets with icon "IconData(U+0E23F)"` (`LucideIcons.listPlus`) at line 302.
  3. `test/fluid_player_horizontal_swipe_test.dart` (`7` failures): `pumpAndSettle timed out` across expanded/card/arc/linear horizontal swipe tests.

---

## 4. Failures Encountered & Root Causes

1. **`FlacDownloadWorker.kt` — `Unresolved reference 'pathprovider'` / `'PathProviderPlugin'`:**
   - **Root cause:** `path_provider_android 2.3.1` replaced the legacy `io.flutter.plugins.pathprovider.PathProviderPlugin` class with `dartPluginClass: PathProviderAndroid` backed by `jni` (`JniPlugin`) and `jni_flutter` (`JniFlutterPlugin`).
   - **Fix:** Replaced `PathProviderPlugin()` with `JniPlugin()` and `JniFlutterPlugin()` in `HeadlessFlacExecutionDelegate`.
2. **`FlacDownloadWorker.kt` — `'onStopped' in 'CoroutineWorker' is final and cannot be overridden`:**
   - **Root cause:** `androidx.work:work-runtime-ktx:2.10.0` marks `CoroutineWorker.onStopped()` as `final`; WorkManager signals stop by cancelling `doWork()`'s coroutine `Job`.
   - **Fix:** Removed `override fun onStopped()`, retained `if (isStopped)` pre-check, and caught `CancellationException` in `HeadlessFlacExecutionDelegate.runBody` (and `FlacWorkerCoordinator.executeDetailed`) to invoke `coordinator.onStopped(..., isUserCancelled = false)` without inferring user cancellation.
3. **`android/build.gradle.kts` — `cannot find symbol: class AppambitSdkFlutterPlugin` in `GeneratedPluginRegistrant.java`:**
   - **Root cause:** `android/build.gradle.kts` unconditionally excluded `**/AppambitSdkFlutterPlugin.kt` to work around a duplicate-file bug in `appambit_sdk_flutter 1.2.1` on case-sensitive filesystems. On Windows's case-insensitive NTFS filesystem, only one file exists on disk, so the exclusion dropped the only plugin class.
   - **Fix:** Restricted `.exclude("**/AppambitSdkFlutterPlugin.kt")` to run only when both differently-cased filenames exist in the plugin directory.
4. **`android/app/build.gradle.kts` & `FlacWorkerCoordinatorTest.kt` — Missing JUnit dependency and non-void test return type:**
   - **Root cause:** `app/build.gradle.kts` lacked `testImplementation("junit:junit:4.13.2")`, and `workerStopDuringInitializationDoesNotDeletePartialAndCleansUp()` used `= runBlocking { ... partialFile.delete() }`, inferring `Boolean` instead of `Unit` (`InvalidTestClassError`).
   - **Fix:** Added `testImplementation("junit:junit:4.13.2")` and annotated `: Unit` on the test method.
5. **`FlacWorkerCoordinator.kt` & `ActiveWorkerRegistry.kt` — 4 `FlacWorkerCoordinatorTest` logic failures:**
   - **Root cause A (Lock retention on direct `cleanupIdempotent` retry):** `cleanupIdempotent` did not persist a non-null `lease` into `storedLease`, so `CleanupRetryOwner` retries passing `lease = null` skipped `jobLockManager.release(...)`.
   - **Root cause B (Contention vs cleanup-retry blocking):** A blanket pre-lock `activeWorkerRegistry.isLiveForJob(jobId)` check caused lock-contention tests (`lockContentionWaitsUntilHolderReleases`, `twoWorkersRacingPastPreLockChecksCannotBothRegisterOrExecute`) to fail immediately instead of waiting on `acquireJobAndPath`, while removing it entirely caused `cleanupRetryFailureBlocksNewWorkerAndRetainsLockUntilRetrySucceeds` to block on the held lock.
   - **Fix:** Saved `lease` into `storedLease` in `cleanupIdempotent`, added `markCleanupRetrying` / `isCleanupRetryingForJob` to `ActiveWorkerRegistry`, and gated the pre-lock rejection on `isCleanupRetryingForJob(jobId)` while keeping `isLiveForJob(jobId)` under the lock.

---

## 5. Files Changed and Why

- `android/app/src/main/kotlin/com/looper/music/flac/FlacDownloadWorker.kt`: Updated selective headless plugin registration (`JniPlugin`, `JniFlutterPlugin`) and `CoroutineWorker` cancellation handling (`CancellationException` -> `onStopped(..., isUserCancelled = false)`).
- `android/app/src/main/kotlin/com/looper/music/flac/FlacWorkerCoordinator.kt`: Propagated `CancellationException` to `onStopped` if unset, persisted `storedLease` on initial `cleanupIdempotent`, marked cleanup-retrying state, and scoped pre-lock rejection to `isCleanupRetryingForJob`.
- `android/app/src/main/kotlin/com/looper/music/flac/ActiveWorkerRegistry.kt`: Added `isCleanupRetrying` tracking (`markCleanupRetrying`, `isCleanupRetryingForJob`).
- `android/build.gradle.kts`: Guarded `AppambitSdkFlutterPlugin.kt` exclusion so it only applies when both case-variant files exist on disk.
- `android/app/build.gradle.kts`: Added `testImplementation("junit:junit:4.13.2")`.
- `android/app/src/test/kotlin/com/looper/music/flac/FlacWorkerCoordinatorTest.kt`: Added explicit `: Unit` return type to `workerStopDuringInitializationDoesNotDeletePartialAndCleansUp`.

---

## 6. Remaining Blockers & Device Validation Boundary

- **Rust toolchain (`rustup`) for `metadata_god`:** `cargokit` requires `rustup` + Android targets to compile `libmetadata_god.so` into the APK.
- **3 upstream UI widget test files (`9` failures):** `home_skeletons_test.dart`, `queue_bottom_sheet_test.dart`, and `fluid_player_horizontal_swipe_test.dart` fail on upstream UI/widget expectations unrelated to the FLAC downloader.
- **Physical Android device testing required:** Production readiness is **not** claimed. A real Android device test against a live Navidrome/OpenSubsonic server is still required to confirm authentication, download, HTTP resume, cancellation, FLAC verification, library insertion, and WorkManager background execution end-to-end.
