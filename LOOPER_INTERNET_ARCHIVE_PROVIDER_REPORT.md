# LOOPER — INTERNET ARCHIVE FLAC PROVIDER IMPLEMENTATION REPORT

**Date:** 2026-12-04  
**Repository:** `C:\Users\advai\.gemini\antigravity\scratch\Music-Research\Looper`  
**Branch / External Backup:** `flac-integration` / `C:\Users\advai\.gemini\antigravity\scratch\Looper_backup_20261202\`  
**Command Centre Routed Skills:** `api-and-interface-design`, `debugging-and-error-recovery`

---

## 1. Files Changed

- **Created:**
  - `lib/features/online/data/internet_archive_client.dart` — Official Internet Archive API client (`advancedsearch.php`, `metadata/{identifier}`), conservative license evaluator (`evaluateArchiveLicense`), original-vs-derivative FLAC classifier/selector (`selectOriginalFlac`), safe URL builder (`buildFileUri`), and resumable HTTP downloader (`downloadFile`) with `fLaC` magic-byte guard and MD5/SHA-1 checksum verification.
  - `lib/features/online/data/internet_archive_provider.dart` — `InternetArchiveProvider` implementing `AudioSourceProvider` (`id: 'internet_archive'`, `requiresAuth: false`, `supportedFormats: {AudioFormat.flac}`), with `searchEligibleRecordings`, `resolveMatch`, `download`, and `downloadResumable`.
  - `lib/features/online/presentation/internet_archive_search_screen.dart` — Minimal search and one-tap FLAC download screen displaying item title, creator, Archive identifier, and license summary.
  - `test/internet_archive_provider_test.dart` — Deterministic unit tests using `MockClient` / `MockClient.streaming` covering search/pagination, licensing, dark/restricted/rate-limited responses, original-vs-derived FLAC selection, lossy rejection, safe URLs, MD5/magic-byte checks, HTTP Range resume, cooperative cancellation, and `DownloadsNotifier.providerRegistry` integration.
- **Modified:**
  - `lib/features/online/data/online_downloader.dart` — Registered `InternetArchiveProvider()` in `_defaultRegistry`, updated `enqueueLossless` to default to `'internet_archive'` (`'archive.org'`) when no OpenSubsonic server is configured, updated `retryFailed` to recognize `'internet_archive:'` jobs, excluded `'internet_archive'` from non-FLAC lossy queries (preserving `YouTubeMusicProvider`), and wired `InternetArchiveProvider.downloadResumable(...)`.
  - `lib/features/online/data/flac_background_worker.dart` — Updated `FlacBackgroundExecutor` to dispatch to `InternetArchiveProvider` (for `providerId == 'internet_archive'` or when `OpenSubsonicProvider` returns `null`) and use `downloadResumable`.
  - `lib/features/online/presentation/online_settings_tiles.dart` — Added `_InternetArchiveSearchTile` (`Public FLAC Search (Internet Archive)`) and marked `_OpenSubsonicServerTile` as optional.

---

## 2. Provider Architecture & Registry Integration

- `DownloadsNotifier.providerRegistry` (`_defaultRegistry`) now contains:
  1. `YouTubeMusicProvider` (`ytmusic` — AAC/Opus, unchanged)
  2. `OpenSubsonicProvider` (`opensubsonic` — optional FLAC/lossy when a user configures a server)
  3. `InternetArchiveProvider` (`internet_archive` — no-account public FLAC)
- When `preferredFormat == AudioFormat.flac`, `OnlineDownloader` filters for `supportedFormats.contains(AudioFormat.flac)`. If no OpenSubsonic server is configured, `OpenSubsonicProvider` returns `null` immediately and `InternetArchiveProvider` resolves without requiring any account.
- Non-FLAC downloads (`preferredFormat != AudioFormat.flac`) explicitly exclude both `'opensubsonic'` and `'internet_archive'`, keeping YouTube Music AAC/Opus behavior unchanged.
- `FlacBackgroundExecutor` (WorkManager headless isolate) supports both `OpenSubsonicProvider` and `InternetArchiveProvider` using the same Isar ownership, claim epochs, `FlacVerifier`, and `MetadataGod` pipeline.

---

## 3. Search & Metadata API Implementation

- **Advanced Search (`https://archive.org/advancedsearch.php`):** Queries `mediatype:(audio)` with Lucene-escaped `title`, optional `creator`, and optional `collection` filters, requesting `identifier`, `title`, `creator`, `album`, `year`, `date`, `collection`, `licenseurl`, `rights`, and `access-restricted-item`, with 1-based `page` and clamped `rows` (`1..50`).
- **Item Metadata (`https://archive.org/metadata/{identifier}`):** Parses item metadata, `server`, `dir`, `is_dark`, `access-restricted-item`, and `files[]`. Handles HTTP 429/5xx as retryable `InternetArchiveException` and rejects malformed JSON.

---

## 4. Source & License Filtering

- `evaluateArchiveLicense` conservatively approves an item **only** when:
  - `licenseurl` points to `creativecommons.org/licenses/...` or `creativecommons.org/publicdomain/...`, **or**
  - `rights` explicitly states `Public Domain`, `Creative Commons`, `CC0`, or `CC-BY` (without `all rights reserved`, `in copyright`, `permission required`, or `restricted`).
- Items with missing, empty, or ambiguous licensing, `is_dark: true`, or `access-restricted-item: true` are rejected and never exposed.

---

## 5. FLAC File-Selection Logic

- `_classifyFile` partitions `files[]` into `originalFlac`, `derivedFlac`, `otherAudio`, and `metadataOrChecksum`.
- `selectOriginalFlac` **only** selects files with `source == 'original'`, no `original` back-reference, FLAC format/extension, safe relative path (rejecting `..`, `\`, leading `/`), and positive `sizeBytes`, preferring entries with `md5`/`sha1` checksums and title token overlap.
- Derived/transcoded FLACs (`source: derivative` or `original` field present) and lossy formats (MP3, Ogg, AAC) are **never** labeled original lossless and **never** substituted when no original FLAC exists.

---

## 6. Download Pipeline Integration

- Reuses `OnlineDownloader` / `FlacBackgroundExecutor`, `.partial` files, `DownloadJobStore`, `RetryPolicy`, `FlacVerifier`, `MetadataGod`, and library insertion.
- `InternetArchiveClient.downloadFile` supports HTTP `Range: bytes=N-` (`206 Partial Content`), resets to byte 0 if `200 OK` ignores `Range`, handles `416`, rejects HTML/JSON/lossy `Content-Type`, verifies `fLaC` (`0x66 0x4C 0x61 0x43`) magic bytes, honors `CancellationToken`, and verifies Archive `md5`/`sha1` checksums before `FlacVerifier.verifyFile` runs.

---

## 7. Tests & Actual Results

| Check | Command | Result |
|---|---|---|
| Static analysis | `flutter analyze` | **Passed** — `No issues found! (ran in 10.9s)` |
| Android Gradle unit tests | `.\gradlew.bat testGithubDebugUnitTest --tests "com.looper.music.flac.FlacWorkerCoordinatorTest" --console=plain` | **Passed** (`BUILD SUCCESSFUL in 44s`, 35 tests) |
| Flutter unit tests | `flutter test --no-pub --reporter expanded test/internet_archive_provider_test.dart` | **Blocked by host WDAC** — `flutter_tester.exe` blocked (`An Application Control policy or security policy has blocked execution`, `process_win.cc:593`) |
| Physical Android device E2E | `adb devices -l` | **Not executed** — no Android device connected |

---

## 8. Remaining Limitations

1. **Windows host WDAC blocks `flutter_tester.exe` and `metadata_god` Rust build scripts (`os error 4551`):** `test/internet_archive_provider_test.dart` passed `flutter analyze` cleanly but could not be executed locally because WDAC blocked `flutter_tester.exe`; run the Flutter test suite on CI / Linux / macOS or a WDAC-exempt host to verify execution.
2. **Physical Android device validation not performed:** No Android device is attached (`adb devices -l` is empty). Live end-to-end verification against `archive.org` on-device has not been executed.
3. **Catalog scope:** Internet Archive provides legitimate Public Domain / Creative Commons / Live Music Archive FLACs, not mainstream commercial studio releases.
