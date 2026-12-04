# PHASE 5D.1 — ANDROID BACKGROUND EXECUTION DESIGN & COMPATIBILITY AUDIT

**Repository:** `C:\Users\advai\.gemini\antigravity\scratch\Music-Research\Looper`  
**Milestone:** 5D.1 (Design & Compatibility Audit Only — No Code/Manifest/Gradle Changes)  
**Prerequisite Baseline:** Stages 5A–5C.1 complete (`flutter analyze` clean; `159 passed, 9 pre-existing UI failures`).

---

## 1. Exact Environment Findings (Verified)

| Component | Verified Version / Value | Source Path & Line(s) |
| :--- | :--- | :--- |
| Flutter / Dart | Flutter `3.50.1` (`stable`), Dart `3.14.0` | `flutter --version` |
| Dart SDK constraint | `^3.11.0` | [pubspec.yaml](file:///C:/Users/advai/.gemini/antigravity/scratch/Music-Research/Looper/pubspec.yaml#L10) |
| Android Gradle Plugin (AGP) | `9.3.1` | [android/settings.gradle.kts](file:///C:/Users/advai/.gemini/antigravity/scratch/Music-Research/Looper/android/settings.gradle.kts#L22) |
| Kotlin | `2.4.20` | [android/settings.gradle.kts](file:///C:/Users/advai/.gemini/antigravity/scratch/Music-Research/Looper/android/settings.gradle.kts#L23) |
| Gradle Wrapper | `9.5.0-all.zip` | [android/gradle/wrapper/gradle-wrapper.properties](file:///C:/Users/advai/.gemini/antigravity/scratch/Music-Research/Looper/android/gradle/wrapper/gradle-wrapper.properties#L5) |
| `compileSdk` / `targetSdk` | `37` / `37` | [android/app/build.gradle.kts](file:///C:/Users/advai/.gemini/antigravity/scratch/Music-Research/Looper/android/app/build.gradle.kts#L12), [L65](file:///C:/Users/advai/.gemini/antigravity/scratch/Music-Research/Looper/android/app/build.gradle.kts#L65) |
| `minSdk` | `29` (Android 10) | [android/app/build.gradle.kts](file:///C:/Users/advai/.gemini/antigravity/scratch/Music-Research/Looper/android/app/build.gradle.kts#L64) |
| `ndkVersion` / Java Toolchain | `28.2.13676358` / Java `17` | [android/app/build.gradle.kts](file:///C:/Users/advai/.gemini/antigravity/scratch/Music-Research/Looper/android/app/build.gradle.kts#L13-L22) |
| Product Flavors | `github`, `play` (`store` dimension) | [android/app/build.gradle.kts](file:///C:/Users/advai/.gemini/antigravity/scratch/Music-Research/Looper/android/app/build.gradle.kts#L79-L83) |
| Manifest Permissions | `INTERNET`, `READ_EXTERNAL_STORAGE` (maxSdk 32), `READ_MEDIA_AUDIO`, `WRITE_EXTERNAL_STORAGE` (maxSdk 29), `WAKE_LOCK`, `VIBRATE`, `FOREGROUND_SERVICE`, `FOREGROUND_SERVICE_MEDIA_PLAYBACK`, `POST_NOTIFICATIONS` | [AndroidManifest.xml](file:///C:/Users/advai/.gemini/antigravity/scratch/Music-Research/Looper/android/app/src/main/AndroidManifest.xml#L2-L11) |
| Existing Services | `LooperTaskService` (task removal handler), `MpvMediaSessionService` (`foregroundServiceType="mediaPlayback"`) | [AndroidManifest.xml](file:///C:/Users/advai/.gemini/antigravity/scratch/Music-Research/Looper/android/app/src/main/AndroidManifest.xml#L234-L247) |
| `Application` class | `LooperApplication extends FlutterApplication` (empty `onCreate()`) | [LooperApplication.kt](file:///C:/Users/advai/.gemini/antigravity/scratch/Music-Research/Looper/android/app/src/main/kotlin/com/looper/music/LooperApplication.kt#L1-L9) |
| WorkManager / Notification pkgs | None (`workmanager`, `flutter_local_notifications`, `androidx.work` are not present) | [pubspec.yaml](file:///C:/Users/advai/.gemini/antigravity/scratch/Music-Research/Looper/pubspec.yaml), [android/app/build.gradle.kts](file:///C:/Users/advai/.gemini/antigravity/scratch/Music-Research/Looper/android/app/build.gradle.kts#L120-L132) |

---

## 2. Existing Architecture Summary

- **Startup & Recovery ([main.dart](file:///C:/Users/advai/.gemini/antigravity/scratch/Music-Research/Looper/lib/main.dart#L30-L51), [L100-L155](file:///C:/Users/advai/.gemini/antigravity/scratch/Music-Research/Looper/lib/main.dart#L100-L155)):** `DbService.init()`, `LocalJsonStore.init()`, and native plugins initialize concurrently before `runApp(...)`. Inside `MyApp.build`, `dbInitializerProvider` awaits `DbService.init()` and `settingsProvider.notifier.initialization`, then fires `downloadsProvider.notifier.recoverPersistedLosslessJobs()` (guarded once per notifier lifecycle via `_startupRecoveryFuture`, clearing on transient error).
- **Queue, Retry & Persistence ([online_downloader.dart](file:///C:/Users/advai/.gemini/antigravity/scratch/Music-Research/Looper/lib/features/online/data/online_downloader.dart), [download_job_store.dart](file:///C:/Users/advai/.gemini/antigravity/scratch/Music-Research/Looper/lib/features/online/data/download_job_store.dart)):**
  - `DownloadsNotifier` manages `_queue`, `_active` (`_maxConcurrent = 2`), `_losslessEpochs`, `_losslessJobFlag`, and `_retryTimers`.
  - Lossless jobs persist in Isar (`DownloadJob` in [models.dart](file:///C:/Users/advai/.gemini/antigravity/scratch/Music-Research/Looper/lib/features/library/domain/models/models.dart#L519-L564)) with composite `jobId`, `epoch` CAS protection, `nextRetryAt`, `retryCount`, `lastFailureClass`, `etag`, `lastModified`, `partialPath`, and `destinationPath`.
  - HTTP `Range`/`If-Range` resume ([open_subsonic_client.dart](file:///C:/Users/advai/.gemini/antigravity/scratch/Music-Research/Looper/lib/features/online/data/open_subsonic_client.dart)) + `FlacVerifier` + Stage 5A.2 write-ahead `reconciling_library` finalization run in Dart.
  - While the app process is alive, `Timer` schedules retries; if Android kills the process, `nextRetryAt` remains persisted in Isar until the next app launch.
- **Native Android Layer ([MainActivity.kt](file:///C:/Users/advai/.gemini/antigravity/scratch/Music-Research/Looper/android/app/src/main/kotlin/com/looper/music/MainActivity.kt#L28-L38), [LooperTaskService.kt](file:///C:/Users/advai/.gemini/antigravity/scratch/Music-Research/Looper/android/app/src/main/kotlin/com/looper/music/LooperTaskService.kt#L8-L36)):** `MainActivity` registers 8 `MethodChannel`s (including `com.looper.music/broadcast` for `rescanMedia`). `MpvMediaSessionService` owns `mediaPlayback` foreground playback.

---

## 3. Strategy Comparison: WorkManager vs. Foreground Service vs. Hybrid

| Dimension | A. WorkManager Only (Native Kotlin + Headless Dart Bridge) | B. Foreground Service (`dataSync`) | C. Hybrid (WorkManager + FGS when needed) |
| :--- | :--- | :--- | :--- |
| **Scheduling & Constraints** | Built-in `OneTimeWorkRequest` with `NetworkType.CONNECTED`, `setInitialDelay` from `nextRetryAt`, and `ExistingWorkPolicy.KEEP` / `REPLACE`. | None built-in; requires custom `JobScheduler`/alarm + wake locks. | WorkManager handles scheduling & constraints. |
| **Process-Death & Reboot Recovery** | Persisted in Android's `WorkManager` SQLite DB; automatically rescheduled across process death and device reboot (`RECEIVE_BOOT_COMPLETED` merged by `work-runtime`). | Killed if user swipes away or OS reclaims; `START_STICKY` without constraints wastes battery and violates Android 12+ background-start rules. | WorkManager wakes work after death/reboot. |
| **Android 14/15/16+ (`targetSdk 37`) Restrictions** | Subject to standard 10-min execution window per attempt; `setExpedited` runs immediately when quota allows. **No FGS background-start restrictions** or `dataSync` 6h/24h quota. | **`FOREGROUND_SERVICE_DATA_SYNC` has a strict 6-hour/24-hour cap on Android 15+**, throws `ForegroundServiceStartNotAllowedException` from background (Android 12+), requires `POST_NOTIFICATIONS` (API 33+) & Play Console FGS justification. | Inherits all FGS `dataSync` restrictions & Play Store review burden whenever FGS is promoted. |
| **Dual-Policy Risk** | Uses **`BackoffPolicy` disabled** (no WorkManager auto-retry); worker returns `Result.success()` after Dart runs and schedules the next `OneTimeWorkRequest` only if Dart persisted `nextRetryAt`. | Single Dart retry policy. | Same, but extra state sync between FGS notification and WorkManager. |
| **Complexity & Compatibility** | Medium: native `androidx.work:work-runtime-ktx` avoids third-party Flutter `workmanager` plugin AGP 9.3.1 / Gradle 9.5.0 / Kotlin 2.4.20 compatibility breakage. | High: notification channels, API 33 permission prompts, API 34+ `FOREGROUND_SERVICE_DATA_SYNC` manifest + Play policy, `LooperTaskService` interaction. | Highest complexity. |

---

## 4. Recommended Architecture & Foreground Service Decision

### Recommendation: **Strategy A — Native Kotlin `WorkManager` Only (First Implementation)**
- **Why not a Foreground Service right now?**
  - Individual lossless FLAC tracks (typically 20–60 MB) are **deferrable** transfers that finish well within WorkManager's 10-minute execution window.
  - Looper already has `targetSdk = 37` and ships on **Google Play** (`play` flavor). Adding `FOREGROUND_SERVICE_DATA_SYNC` introduces Play Store policy declaration requirements, Android 13+ `POST_NOTIFICATIONS` gating, Android 14+ foreground-service type enforcement, and Android 15+ `dataSync` 6-hour runtime caps without solving a demonstrated timeout problem.
  - A foreground service (via `WorkManager.setForeground(ForegroundInfo)`) should only be added later if telemetry/QA shows multi-album bulk queues exceeding 10 minutes in the background.
- **Why Native Kotlin `WorkManager` instead of the `workmanager` pub plugin?**
  - Looper uses **AGP 9.3.1, Gradle 9.5.0, Kotlin 2.4.20, and `compileSdk = 37`**. Direct `androidx.work:work-runtime-ktx` in `android/app/build.gradle.kts` avoids third-party plugin build breaks and gives Looper full control over:
    1. Unique work naming (`looper_flac_<sha256_or_sanitized_jobId>`).
    2. `MainActivity.activeEngine` fast-path vs. headless background `FlutterEngine` cold-start.
    3. Zero duplicate retry counters (`Result.success()` always returned to WorkManager; Dart's `RetryPolicy` + `nextRetryAt` in Isar remain the sole authority).

### Communication & Duplicate-Execution Prevention Across Process Boundaries
1. **Dart -> Native (`com.looper.music/background_downloads` `MethodChannel`):**
   - `scheduleJob(jobId, delayMs, requiresNetwork: true)` -> `WorkManager.enqueueUniqueWork("flac:$jobId", ExistingWorkPolicy.REPLACE, request)`.
   - `cancelJob(jobId)` -> `WorkManager.cancelUniqueWork("flac:$jobId")`.
2. **Native -> Dart Execution (`FlacDownloadWorker : CoroutineWorker`):**
   - **Case 1: Foreground / Warm Process (`MainActivity.activeEngine != null`):** Signals `DownloadsNotifier` on the main isolate via `MethodChannel` to execute/recover `jobId` in the existing `DownloadsNotifier` (which already holds `_active` and `_losslessEpochs` locks) and awaits completion.
   - **Case 2: Cold Process (App killed, `MainActivity.activeEngine == null`):** Spawns a single background `FlutterEngine` running `@pragma('vm:entry-point') void flacBackgroundEntrypoint()`. That entrypoint initializes `DbService.init()`, `LocalJsonStore.init()`, `MetadataGod.initialize()`, and runs a single-job headless executor against `IsarDownloadJobStore` + `OpenSubsonicProvider` + `FlacVerifier` + Stage 5A.2 reconciliation.
   - **Cross-Worker / Cross-Isolate Lock:**
     - `WorkManager` `ExistingWorkPolicy.REPLACE` / `KEEP` prevents two workers for the same `jobId` from running simultaneously.
     - Additionally, `IsarDownloadJobStore.transitionState(jobId, expectedEpoch: ..., toStatus: DownloadJobStatus.downloading)` acts as an atomic CAS gate in Isar: if a worker or foreground isolate already claimed/cancelled the job, `epoch` changed and the second runner exits immediately without touching `.partial` or `Song`.

---

## 5. Lifecycle Diagram

```text
[User taps Download FLAC]
   │
   ▼
Isar: enqueueIfAbsent(status=queued, epoch=1) ──► Dart schedules WorkManager unique work (delay=0, NetworkType.CONNECTED)
   │
   ├─► [App stays foregrounded] ──► DownloadsNotifier executes directly (Range/ETag + FlacVerifier + reconciling_library -> completed)
   │                                and cancels WorkManager unique work on completion/cancellation.
   │
   └─► [User backgrounds app / OS kills process]
          │
          ├─► [Network unavailable] ──► WorkManager holds job (OS-guaranteed constraint; waits for connectivity).
          │
          ├─► [Transient error -> retrying, nextRetryAt=T]
          │      └─► Enqueues WorkManager unique work with initialDelay = T - now (best-effort OS scheduling, not exact-alarm).
          │
          ├─► [Device reboots] ──► WorkManager RescheduleReceiver restores pending work; on wake, Dart reconciles .partial bytes.
          │
          ├─► [User cancels download] ──► cancelJob(jobId) -> epoch++, status=cancelled, nextRetryAt=null + WorkManager.cancelUniqueWork.
          │                               Any late worker fails epoch CAS and exits.
          │
          └─► [User Force-Stops app] ──► Android clears ALL WorkManager jobs & alarms (OS behavior: NOT recoverable until user
                                         manually relaunches app, at which point dbInitializerProvider runs recoverPersistedLosslessJobs()).
```

> **Guaranteed vs. Best-Effort:** Android **guarantees** `WorkManager` persistence across process death and reboot (unless Force-Stopped) and **guarantees** `NetworkType.CONNECTED` gating before running. Exact wall-clock wake time for `initialDelay` is **best-effort** (subject to Doze/App Standby batching).

---

## 6. Android API-Level Compatibility & Permission Matrix (`minSdk 29` .. `targetSdk 37`)

| API Level | Behavior / Restriction | Impact on WorkManager-Only Design |
| :--- | :--- | :--- |
| **API 29–30 (Android 10–11)** | Scoped storage enforced; `WorkManager` uses `JobScheduler`. | App-internal/configured download dirs + `MediaScannerConnection` work normally; no new permissions needed. |
| **API 31–32 (Android 12–12L)** | `PendingIntent` mutability flags; expedited jobs (`setExpedited`) available with quota. | Standard `androidx.work:work-runtime-ktx` handles `JobScheduler` `PendingIntent`s internally. |
| **API 33 (Android 13)** | `POST_NOTIFICATIONS` runtime permission required for notifications. | **Zero gating** for WorkManager-only (no mandatory foreground notification). |
| **API 34 (Android 14)** | `foregroundServiceType` mandatory for FGS; `MpvMediaSessionService` already declares `mediaPlayback`. | WorkManager-only avoids `FOREGROUND_SERVICE_DATA_SYNC` manifest/runtime requirements. |
| **API 35–37 (Android 15–17)** | `dataSync` FGS 6-hour/24h timeout; stricter background FGS launch restrictions. | WorkManager-only bypasses `dataSync` FGS timeout; `WorkManager` `JobScheduler` window (~10 min/attempt) suffices for single-track FLACs. |

*Note: `androidx.work:work-runtime-ktx` automatically merges `ACCESS_NETWORK_STATE`, `WAKE_LOCK`, and `RECEIVE_BOOT_COMPLETED` into the merged manifest.*

---

## 7. Staged Implementation Plan (With Approval Gates)

| Stage | Scope & Files | Dependencies / DB | Acceptance & Rollback |
| :--- | :--- | :--- | :--- |
| **5D.2: Native WorkManager Bridge & Scheduling** | Add `androidx.work:work-runtime-ktx` in [android/app/build.gradle.kts](file:///C:/Users/advai/.gemini/antigravity/scratch/Music-Research/Looper/android/app/build.gradle.kts); add `BackgroundDownloadScheduler` + `FlacDownloadWorker.kt` in `android/app/src/main/kotlin/com/looper/music/`; add `BackgroundDownloadBridge` in `lib/features/online/data/`; wire `schedule` / `cancel` calls in [online_downloader.dart](file:///C:/Users/advai/.gemini/antigravity/scratch/Music-Research/Looper/lib/features/online/data/online_downloader.dart). | Add `androidx.work:work-runtime-ktx` (pin stable AGP 9 compatible version, e.g. `2.10.x`). **No Isar schema changes.** | **Gate:** `flutter analyze`, unit tests with fake bridge, APK build (`--flavor github` & `--flavor play`), and emulator process-kill recovery pass. **Rollback:** Disable bridge registration; Dart `Timer` + startup recovery continue unchanged. |
| **5D.3: Headless Cold-Start Worker & Device Verification** | Add `@pragma('vm:entry-point')` headless Dart runner for `MainActivity.activeEngine == null` cold starts; handle `rescanMedia` safely without `Activity` context; execute physical-device / emulator matrix. | **No Isar schema changes.** | **Gate:** All 12 test scenarios pass on Android device/emulator (kill during transfer, kill during `retrying`, reboot, network drop, cancel). |

---

## 8. Testing Strategy & Device Acceptance Criteria

- **Unit Tests (Desktop `flutter test`):**
  - Mock `BackgroundDownloadBridge` verifying `scheduleJob` on `enqueueLossless` & `retrying` (`delayMs` matches `nextRetryAt`), `cancelUniqueWork` on `cancel`/`cancelAll`/permanent failure, and no bridge calls for YouTube Music `enqueue()`.
  - Two concurrent triggers / stale epoch CAS rejection in `IsarDownloadJobStore`.
- **Android Instrumented / Native Tests:**
  - `WorkManagerTestInitHelper` verifying unique work replacement (`ExistingWorkPolicy.REPLACE`), `NetworkType.CONNECTED` constraint, and `initialDelay` propagation.
- **Physical Device / Emulator Acceptance Tests:**
  1. Process kill (`adb shell am kill`) during active FLAC transfer -> WorkManager wakes -> `206` HTTP resume -> `FlacVerifier` -> `Song` inserted.
  2. Process kill during `retrying` (`nextRetryAt` in future) -> WorkManager fires after delay -> resumes and completes.
  3. Duplicate worker / app launch race -> only one attempt runs (`epoch` CAS rejects second).
  4. Device reboot (`adb reboot`) -> pending work resumes when network connects.
  5. Airplane mode toggle -> WorkManager pauses until connectivity returns.
  6. Cancel while queued / active -> `WorkManager` cancelled + `epoch` bumped -> never resurrected.
  7. Force-stop (`adb shell am force-stop`) -> OS stops work; subsequent user launch recovers via `dbInitializerProvider`.

---

## 9. Risks, Limitations & Unresolved Questions

1. **Android 15+ / `compileSdk 37` WorkManager version verification:** Need to confirm the exact `androidx.work:work-runtime-ktx` version compatible with AGP `9.3.1` / Kotlin `2.4.20` during Stage 5D.2 Gradle sync.
2. **Headless `MetadataGod` & `DbService` initialization:** `MetadataGod` (`flutter_rust_bridge 2.11.1`) and `Isar` must initialize cleanly in a background `FlutterEngine` when `MainActivity.activeEngine == null`; `rescanMedia` in [MainActivity.kt](file:///C:/Users/advai/.gemini/antigravity/scratch/Music-Research/Looper/android/app/src/main/kotlin/com/looper/music/MainActivity.kt) must also be callable from `Application` context (`MediaScannerConnection.scanFile`) when no `Activity` exists.
3. **Force-Stop limitation (OS-enforced):** By Android OS design, `Force Stop` disables all `WorkManager` jobs until the user manually opens the app again.
4. **Live Navidrome + Android physical device testing** remains unexecuted until Stage 5D.2/5D.3.
