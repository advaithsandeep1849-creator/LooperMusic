# PHASE 5B.1 — FOCUSED HTTP RESUME SAFETY AUDIT REPORT

**Repository:** `C:\Users\advai\.gemini\antigravity\scratch\Music-Research\Looper`  
**Milestone:** 5B.1 (Focused HTTP Resume Safety Audit)  
**Scope:** Audit & hardening of Stage 5B HTTP resume, verification, cancellation, and persistence. No Stage 5C retry scheduler, `WorkManager`, Android foreground service, or YouTube Music changes were made.

---

## 1. Exact Source Findings & Fixes Applied

### 1.1 HTTP 416 Handling & Mandatory FLAC Verification
- **Audit Finding:** `OpenSubsonicClient.streamTrack` (`lib/features/online/data/open_subsonic_client.dart`) previously accepted a `416 Range Not Satisfiable` partial file as complete based on `Content-Range: bytes */<total>` matching `existingBytes`, `expectedTotalBytes`, and `fLaC` magic prefix, **without** checking whether `ETag` or `Last-Modified` had changed on the `416` response. Meanwhile, `DownloadsNotifier._executeDownload` (`lib/features/online/data/online_downloader.dart`) always ran `FlacVerifier.verifyFile(partialFile.path)` afterward before `reconcilingLibrary`, rename, or `Song` insertion.
- **Fix Applied:** In `open_subsonic_client.dart` (`L551–570`), `416` now verifies `etagOk` (when `expectedEtag` is set, `responseEtag` must be present and equal) and `lastModOk` (when `expectedEtag` is absent and `expectedLastModified` is set, `responseLastModified` must be present and equal) before treating the existing `.partial` file as complete. If the validator changed or is missing, `streamTrack` falls through to the `allow416Restart` path, deletes the stale `.partial` file, and restarts once from byte `0`.
- **Verification Guarantee:** `FlacVerifier.verifyFile(partialFile.path)` still runs unconditionally for `AudioFormat.flac` before `reconcilingLibrary`, rename, or `Song` insertion; corrupt or incomplete files cannot enter the `Song` library.

### 1.2 HTTP 206 Validation (Range, Length, and Missing/Changed Validators)
- **Audit Finding:** `OpenSubsonicClient.streamTrack` validated `Content-Range` start offset, `end >= start`, `end < total`, `Content-Length == rangeLength`, and changed `ETag`/`Last-Modified` when present on `206`. Two edge cases were identified:
  1. If `expectedEtag` (or `expectedLastModified`) was recorded on the prior transfer and the `206` response **omitted** the validator header entirely, `206` was still allowed to append.
  2. On chunked `206` responses where `Content-Length` was omitted, excess bytes beyond `Content-Range` length were written to `partialFile` before the post-stream length check threw.
- **Fix Applied:**
  1. In `open_subsonic_client.dart` (`L693–716`), `206` now rejects **both** missing and mismatched `ETag` (when `expectedEtag` is set) and missing or mismatched `Last-Modified` (when `expectedEtag` is absent and `expectedLastModified` is set), draining the response without appending.
  2. In `onChunk` (`L784–792`), `streamTrack` now checks `if (expectedStreamLength != null && totalReceived + chunk.length > expectedStreamLength)` **before** calling `sink.add(chunk)` so oversized payloads never append excess bytes to `.partial`.

### 1.3 HTTP 200 Restart
- **Audit Finding:** Confirmed in `open_subsonic_client.dart` (`L717–745`): when `status == 200` and `effectiveResumeFromByte > 0`, `effectiveResumeFromByte` is reset to `0`, `restartingFromZero = true`, and `partialFile` is opened with `FileMode.write` (truncating the old partial file). Old partial bytes cannot remain appended.

### 1.4 HTTP 416 Restart & Loop Prevention
- **Audit Finding:** Confirmed in `open_subsonic_client.dart` (`L595–618`): oversized, malformed, or stale `.partial` files delete the invalid `.partial` and recurse once with `resumeFromByte: 0, allow416Restart: false`. A second `416` throws `OpenSubsonicHttpException(code: 416, isPermanent: false)` and never loops.

### 1.5 Cancellation, Epoch Serialization & Safe Partial Persistence
- **Audit Finding:** `DownloadsNotifier._executeDownload` (`lib/features/online/data/online_downloader.dart`) invoked `unawaited(transitionLossless(...))` from `onTransferMetadata` (both at header receipt and at the end of `streamTrack`). An in-flight `unawaited` transition at the end of `streamTrack` could race with `await transitionLossless(DownloadJobStatus.verifying, ...)` on the same `currentEpoch`, causing a false epoch mismatch that aborted a valid download.
- **Fix Applied:**
  1. Serialized all `transitionLossless(...)` calls inside `_executeDownload` using a per-job `Future<void> txChain` queue (`online_downloader.dart` `L576–625`) so metadata updates and lifecycle transitions execute strictly in order against `currentEpoch`.
  2. Removed the redundant end-of-stream `onTransferMetadata` call in `open_subsonic_client.dart` (`OpenSubsonicStreamResult` already returns `totalBytesOnDisk`, `expectedTotalBytes`, `etag`, and `lastModified` directly for the `verifying` transition).
  3. Confirmed `_consumeStreamWithCancellation` cancels the `StreamSubscription` promptly when `cancel.isCancelled` becomes `true`, preventing further writes, and recoverable failures (`SocketException`, `TimeoutException`, `http.ClientException`, `OpenSubsonicException` with `isPermanent: false`) preserve only validated `.partial` files.

---

## 2. Changed Files
- [lib/features/online/data/open_subsonic_client.dart](file:///C:/Users/advai/.gemini/antigravity/scratch/Music-Research/Looper/lib/features/online/data/open_subsonic_client.dart)
- [lib/features/online/data/online_downloader.dart](file:///C:/Users/advai/.gemini/antigravity/scratch/Music-Research/Looper/lib/features/online/data/online_downloader.dart)
- [test/http_flac_resume_test.dart](file:///C:/Users/advai/.gemini/antigravity/scratch/Music-Research/Looper/test/http_flac_resume_test.dart)

---

## 3. Verification & Test Results

1. **`flutter analyze`**: `No issues found! (ran in 9.1s)`
2. **Stage 5B.1 Targeted Tests (`67 passed, 0 failed`):**
   - Command: `flutter test test/http_flac_resume_test.dart test/open_subsonic_provider_test.dart test/download_job_store_test.dart test/isar_download_job_store_test.dart test/flac_verifier_test.dart`
   - New regression tests added in `test/http_flac_resume_test.dart`:
     - `rejects 206 with missing ETag when expectedEtag was recorded and rejects oversized chunked 206`
     - `416 with changed ETag restarts cleanly from byte 0 and repeated 416 never loops`
   - All 12 tests in `test/http_flac_resume_test.dart` and all 67 targeted tests passed.
3. **Full `flutter test` suite:**
   - Result: **151 passed, 9 failed** (`01:32 +151 -9: Some tests failed.`).
   - Compared against established baseline (**121 passed / 9 pre-existing failures**): **+30 new passing tests**, **0 new failures** introduced (all 9 failures are the pre-existing `home_skeletons_test.dart` x1, `queue_bottom_sheet_test.dart` x1, `fluid_player_horizontal_swipe_test.dart` x7).

---

## 4. Remaining Limitations
- All Stage 5B / 5B.1 HTTP resume tests ran against a local `dart:io` `HttpServer`; live Navidrome/OpenSubsonic server testing on Android remains to be verified later.
- Stage 5C (retry/backoff scheduling) and Stage 5D (`WorkManager` / Android foreground services) remain unimplemented.
