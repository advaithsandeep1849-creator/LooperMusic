# Phase 5 (Milestone 5) Engineering Audit Report — Download Lifecycle & Reliability

**Repository:** `C:\Users\advai\.gemini\antigravity\scratch\Music-Research\Looper`  
**Audit Mode:** Strictly read-only. No source code, configuration, dependencies, or schemas were modified, and Stage 5A / Milestone 5 implementation has **not** begun.  
**Reference Baseline:** `PHASE_4_FINAL_CONSOLIDATED_REPORT.md` (`121 passed, 9 pre-existing failed`).

---

## 1. Executive Summary

Milestones 1–4.1.1 delivered the `AudioSourceProvider` abstraction, ISRC-first `RecordingIdentifier`, secure OpenSubsonic/Navidrome integration, and off-UI-isolate FLAC + PCM MD5 verification. However, the **download execution lifecycle** in `DownloadsNotifier` (`lib/features/online/data/online_downloader.dart`) remains an **in-memory, single-process, non-resumable queue**:
1. **Verified — No queue persistence:** Queue state (`_queue`, `_active`, `state`) lives only in RAM and is lost on process death or device reboot.
2. **Verified — No HTTP resume:** `streamTrack` (`open_subsonic_client.dart`) always opens `.partial` with `FileMode.write`, lacks `Content-Range` / `ETag` / `Last-Modified` validation, and deletes `.partial` on any error or cancellation.
3. **Verified — No download foreground service:** `AndroidManifest.xml` has `minSdk = 29`, `targetSdk = 37`, and only declares `LooperTaskService` and `MpvMediaSessionService` (`mediaPlayback`). Backgrounded downloads are vulnerable to OS throttling/termination, and `LooperTaskService.onTaskRemoved` can call `Process.killProcess(myPid())`.

A staged Milestone 5 implementation (**5A–5E**) is recommended, combining an Isar-backed `DownloadJob` queue, a short-lived Kotlin `dataSync` foreground service with Android 15+ `onTimeout()` handling + `WorkManager` fallback, and a strict `Range`/`If-Range`/`Content-Range` resume protocol gated by `FlacVerifier`.

---

## 2. Current Implementation Audit & Exact Source References (Verified)

### 2.1 Complete Lifecycle Trace (OpenSubsonic FLAC)

| Lifecycle Stage | Verified Current Behavior | Exact Source Reference(s) |
| :--- | :--- | :--- |
| **1. Enqueue** | `enqueueLossless(song)` creates key `'flac:${song.videoId}'`, adds `DownloadItem(queued)` to Riverpod `state`, appends to `_queue`, calls `_pumpQueue()`. | `online_downloader.dart` L141–153; `song_options_bottom_sheet.dart` L548–562 |
| **2. Queue State** | In-memory `Notifier<Map<String, DownloadItem>>` with `_queue = <String>[]` and `_active = <String>{}`. | `online_downloader.dart` L103–125 |
| **3. Process Survival** | **None.** State is lost completely if Android kills the app or device reboots. | `online_downloader.dart` L103–125 |
| **4. Concurrency** | `_maxConcurrent = 2`, enforced in `_pumpQueue()`. | `online_downloader.dart` L105, L187–209 |
| **5. Progress** | `0.1` (dequeued) -> `0.15` (pre-download) -> `0.15..0.95` (HTTP stream) -> `0.85..0.95` (`FlacVerifier`) -> `1.0` (`completed`). | `online_downloader.dart` L196, L288, L290–291, L304–307, L393 |
| **6. Cancellation** | `cancel(id)` removes `id` from `_queue`, `_active`, and `state`. `CancellationToken(() => !_active.contains(id))` is polled per HTTP chunk and every 50 ms in `IsolateFlacFrameBackend`. Stalled HTTP sockets are not immediately closed mid-chunk. | `online_downloader.dart` L161–166, L227–228; `open_subsonic_client.dart` L440–442; `flac_verifier.dart` L553–558 |
| **7. Backgrounding** | No download foreground service exists; OS Doze/Standby can throttle or kill downloads when playback is inactive. | `AndroidManifest.xml` L234–247 |
| **8. Process Death / Task Swipe** | Active downloads terminate; `LooperTaskService.onTaskRemoved` calls `Process.killProcess(myPid())` if `MainActivity.stopOnTaskRemoved` is true. | `LooperTaskService.kt` L15–35 |
| **9. Connectivity Loss** | `SocketException`/`TimeoutException`/`ClientException` -> `DownloadStatus.failed` (no automatic retry); `finally` deletes `.partial`. | `open_subsonic_client.dart` L385–397; `online_downloader.dart` L397–410 |
| **10. Resume Support** | **Not wired.** `streamTrack` accepts `resumeFromByte` and sends `Range`, but uses `FileMode.write`, never parses `Content-Range`/`ETag`, and deletes `.partial` on failure. | `open_subsonic_client.dart` L375–377, L432, L480–517; `online_downloader.dart` L405–410 |
| **11. Duplicate Prevention** | In-memory check blocks duplicate active/queued `id`; sheet checks `localTwin?.originalFormat == 'flac'`. | `online_downloader.dart` L129–132, L145–148; `song_options_bottom_sheet.dart` L536–543 |
| **12. File Conflicts** | `resolveUniqueFile()` appends ` (2)`, ` (3)`, etc.; never overwrites existing files. | `online_downloader.dart` L47–59 |
| **13. Crash `.partial` Recovery** | **None.** Hard kill (`SIGKILL`) leaves orphaned `.partial` files in `Music/Looper`. | `online_downloader.dart` L285, L405–410 |
| **14. Repeat Verification** | `FlacVerifier.verifyFile` always reads from byte `0` (`fLaC` + `STREAMINFO` + all frames + `PCM MD5`), making post-resume verification safe. | `flac_verifier.dart` L168–402 |
| **15. Isar & MediaStore** | Only after `FlacVerifier` returns `verified`: `rename` -> `MetadataGod.writeMetadata` -> `isar.songs.put` -> `DownloadFolders.remember` -> `enrichLibrary` -> `MethodChannel('com.looper.music/broadcast').invokeMethod('rescanMedia')`. | `online_downloader.dart` L324–389; `MainActivity.kt` L224–232; `db_service.dart` L24–31 |

---

## 3. Android Execution Architecture Analysis

### Verified Project Configuration (`android/app/build.gradle.kts`, `AndroidManifest.xml`)
- `minSdk = 29` (Android 10), `compileSdk = 37`, `targetSdk = 37` (`build.gradle.kts` L12, L64–65).
- `POST_NOTIFICATIONS` and `FOREGROUND_SERVICE` are already declared (`AndroidManifest.xml` L9, L11); only `FOREGROUND_SERVICE_MEDIA_PLAYBACK` is declared (`L10`), not `FOREGROUND_SERVICE_DATA_SYNC`.
- `UpdateNotifier.kt` (`L33–36`) already uses `android.app.NotificationChannel` natively (zero external notification plugin dependency needed).

### Android 14+ & 15+ Constraints & Recommended Architecture
- **Android 14+ (API 34+):** Requires `<uses-permission android:name="android.permission.FOREGROUND_SERVICE_DATA_SYNC"/>` and `android:foregroundServiceType="dataSync"` on the service.
- **Android 15+ (API 35+, enforced because `targetSdk = 37`):** `dataSync` foreground services are capped at **6 hours of cumulative execution per 24 hours**. When exceeded, Android invokes `Service.onTimeout(startId, fgsType)` and throws `RemoteServiceException` if `stopSelf()` is not called promptly.
- **Recommended Hybrid Architecture:**
  1. **Active Foreground Session (`LooperDownloadService`, `foregroundServiceType="dataSync"`):** Started only while `DownloadsNotifier` has active/queued jobs; displays an `IMPORTANCE_LOW` progress notification with a **Cancel** action; calls `stopSelf()` immediately when the queue empties; implements `onTimeout()` to pause active downloads (persisting `downloadedBytes`), schedule `WorkManager` continuation, and call `stopSelf()`.
  2. **Process-Death / Reboot / Timeout Continuation (`WorkManager`):** Enqueues a `OneTimeWorkRequest` with `NetworkType.CONNECTED` (and `setExpedited` / `UserInitiatedDataTransfer` where supported) to resume paused/queued `DownloadJob`s after app kill, `onTimeout`, or device reboot.
  3. **`LooperTaskService` Coordination (`LooperTaskService.kt` L15–35):** Do not call `Process.killProcess(myPid())` in `onTaskRemoved` while downloads are active unless `WorkManager` has already persisted and scheduled recovery.

---

## 4. Recommended Resumable Download Protocol

1. **Initial Request:** `GET /rest/stream.view?id={id}&format=raw` -> capture `ETag`, `Last-Modified`, `Accept-Ranges`, and `Content-Length` from response headers; store on `DownloadJob`.
2. **Resumed Request (`offset = partialFile.length() > 0`):**
   - Send `Range: bytes=$offset-` and `If-Range: $etagOrLastModified` (when a validator exists).
3. **Strict Response Validation (Never append blindly):**
   - **`206 Partial Content`:** Parse `Content-Range: bytes <start>-<end>/<total|*>`. Require `<start> == offset` AND matching `ETag`/`Last-Modified` (if previously recorded) AND audio `Content-Type` (not HTML/JSON/lossy). Append via `FileMode.append`. On any mismatch, truncate `.partial` (`FileMode.write`), reset `offset = 0`, and restart from byte `0`.
   - **`200 OK` when `offset > 0`:** Server ignored `Range` or `If-Range` detected a changed source -> truncate `.partial`, reset `offset = 0`, verify `fLaC` magic on first 4 bytes, and stream from `0`.
   - **`416 Range Not Satisfiable`:** If `Content-Range: bytes */<total>` with `<total> == offset`, treat transfer as complete and run `FlacVerifier`; otherwise truncate and restart from `0`.
4. **Completion Gate:** Always run `FlacVerifier.verifyFile(partialPath)` from byte `0` before `rename`, `MetadataGod.writeMetadata`, or Isar `put`. Never expose `.partial` in Isar or MediaStore.

---

## 5. Recommended Persistent Queue Design

- **Storage Choice — Isar `@collection class DownloadJob` (registered in `DbService.init` `db_service.dart` L24–31, preferred over `LocalJsonStore`):**
  - `LocalJsonStore` is best-effort (`try/catch` swallowing write errors) and rewrites a whole JSON file, risking torn writes on crash. Isar (`isar_community: ^3.3.2`) is already open and provides ACID `writeTxn` guarantees and indexed queries.
- **Proposed Schema Fields (`DownloadJob`, additive in Stage 5A):**
  - `jobId` (`@Index(unique: true)` — e.g. `'flac:<videoId>'` or `'yt:<videoId>'`)
  - `providerId`, `serverId`, `sourceTrackId`, `requestId`
  - `title`, `artist`, `album`, `isrc`, `preferredFormat`
  - `partialPath`, `destinationPath`
  - `downloadedBytes`, `expectedBytes`, `etag`, `lastModified`
  - `status` (`@Index()` — `queued`, `downloading`, `paused`, `verifying`, `completed`, `failed`, `cancelled`)
  - `retryCount`, `failureReason`, `createdAt`, `updatedAt`
- **Startup Recovery:** Reset any `downloading` / `verifying` jobs left over from a crash to `queued` (preserving `downloadedBytes` if `.partial` exists on disk), sweep orphaned `.partial` files without a `DownloadJob`, and pump the queue.

---

## 6. Failure and Recovery Matrix (Recommended)

| Failure Mode | Classification | Recovery Behavior |
| :--- | :--- | :--- |
| Wi-Fi/mobile network drop / `SocketException` / `TimeoutException` | **Retryable** (max 3–5, exponential backoff) | Keep `.partial` + `downloadedBytes`; transition to `paused`/`queued`; resume via `Range` when `NetworkType.CONNECTED`. |
| HTTP `5xx` / server disconnect | **Retryable** (bounded backoff) | Keep `.partial`; retry with `Range` + `If-Range`. |
| HTTP `401` / `403` (auth failure) | **Permanent** (until user updates credentials) | Pause/fail job with auth prompt; keep `.partial` or clean up on user cancel. |
| HTTP `404` (track removed) | **Permanent** | Mark `failed`, delete `.partial`. |
| App process death (`SIGKILL`) / Device reboot | **Recoverable** | On restart / `WorkManager`, recover `DownloadJob` from Isar and resume from `partialFile.length()`. |
| Android 15+ `dataSync` `onTimeout` | **Recoverable** | Flush `.partial`, persist `downloadedBytes`, schedule `WorkManager`, call `stopSelf()`. |
| Insufficient storage (`ENOSPC` / `FileSystemException`) | **Permanent** (user action needed) | Fail job with clear disk-space error; delete `.partial` if unrecoverable. |
| Destination file conflict | **Handled automatically** | `resolveUniqueFile()` generates `Name (2).flac`; existing files untouched. |
| User cancellation | **Permanent (user intent)** | Abort HTTP socket + `FlacVerifier` isolate, delete `.partial`, mark/remove job. |
| Corrupted `.partial` / `FlacIntegrityException` | **Permanent** (1 optional clean-slate retry if `Range` resume corrupted, then fail) | Never rename or insert into Isar; delete `.partial`. |
| `MetadataGod` tag-write failure | **Non-fatal warning** | Log warning; file is already `FlacVerifier`-verified, proceed to Isar/MediaStore. |
| Isar `put` failure | **Retryable / Error** | Surface error; do not report completed until persisted. |

---

## 7. Testing Strategy

1. **Dart Unit Tests (Mocked Storage/HTTP):** `DownloadJob` persistence/transitions, duplicate prevention, backoff, orphan `.partial` sweep, `Content-Range`/`ETag`/`200`/`416` handling, cancellation during streaming & `FlacVerifier`, disk-full handling, YouTube Music `enqueue()` regression.
2. **Mocked HTTP Integration Tests (`HttpServer.bind` on `127.0.0.1`):** Real TCP byte-range serving, mid-transfer socket drop + `Range` resume + full `FlacVerifier` + `PcmMd5Status.verified`, changed `ETag` mid-resume, server without `Range` support (`200 OK`).
3. **Real Android Device / Emulator Tests (Pending Android SDK):** Backgrounded FLAC download under Doze, swipe-away task removal, airplane-mode toggle -> automatic resume, Android 14+ notification permission & channel, Android 15+ `onTimeout` simulation.

---

## 8. Proposed Staged Implementation Plan (5A–5E)

| Stage | Scope | Files Expected to Change | Dependencies | Acceptance Criteria & Rollback |
| :--- | :--- | :--- | :--- | :--- |
| **5A: Persistent `DownloadJob` & Startup Recovery** | Add `DownloadJob` Isar `@collection`, run `build_runner`, wire `DownloadsNotifier` persistence + orphan `.partial` cleanup. | `models.dart`, `models.g.dart`, `db_service.dart`, `online_downloader.dart`, new `download_job_store.dart` | None | Jobs survive restart; orphan `.partial` cleaned; rollback by removing collection. |
| **5B: Safe Resumable OpenSubsonic Downloads** | Add `If-Range`, `Content-Range`, `ETag`/`Last-Modified`, `206`/`200`/`416` handling, `FileMode.append`, immediate socket close on cancel. | `open_subsonic_client.dart`, `open_subsonic_provider.dart`, `online_downloader.dart` | None | Resumed FLAC passes `FlacVerifier`; proxy `200 OK` / changed `ETag` restarts cleanly. |
| **5C: Retry, Backoff & Storage Robustness** | Exponential backoff for transient network errors, `ENOSPC` detection, retry limits. | `online_downloader.dart`, `download_job_store.dart` | None | Transient errors retry cleanly; permanent errors fail without loops. |
| **5D: Android Foreground Service & `WorkManager`** | Add `LooperDownloadService.kt` (`dataSync`), `NotificationChannel`, `onTimeout()` handler, `FOREGROUND_SERVICE_DATA_SYNC`, `WorkManager` continuation. | `AndroidManifest.xml`, `build.gradle.kts`, `MainActivity.kt`, `LooperTaskService.kt`, new `LooperDownloadService.kt` | `androidx.work:work-runtime-ktx` | Service starts/stops cleanly with queue; `onTimeout` hands off to `WorkManager`. |
| **5E: Integration & Device Verification** | `127.0.0.1` `HttpServer` resume tests + Android APK build + live Navidrome/device tests. | `test/resumable_download_test.dart`, integration tests | Android SDK + test device | Full test suite + live Android device verification pass. |

---

## 9. Assumptions, Unresolved Questions & Final Recommendation

- **Assumptions vs. Verified:** All current lifecycle behaviors in Section 2 and Android manifest/Gradle settings in Section 3 are **verified** from source. Server `Range`/`If-Range` behavior and Android 15+ `onTimeout()` behavior on physical OEM devices are **unverified** live (pending Stage 5B/5D/5E and Android SDK availability).
- **Unresolved Questions:**
  1. Integrate `WorkManager` natively in Kotlin (`androidx.work:work-runtime-ktx`) alongside `LooperDownloadService.kt` (minimal, no new Dart plugin) vs. a Flutter plugin.
  2. Install Android SDK before Stage 5D/5E (Stages 5A–5C can be implemented and unit-tested in Dart on Windows immediately).
- **Final Recommendation:** Proceed sequentially with **Stage 5A** first, keeping existing YouTube Music downloading untouched at every stage.
