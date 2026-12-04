# PHASE 5B IMPLEMENTATION REPORT — Reliable HTTP FLAC Transfers

**Repository:** `C:\Users\advai\.gemini\antigravity\scratch\Music-Research\Looper`  
**Milestone:** 5B (Reliable HTTP FLAC Transfers)  
**Scope:** Stage 5B only. No retry/backoff scheduler (Stage 5C), `WorkManager`, or Android foreground service changes (Stage 5D) were implemented, and the existing YouTube Music AAC/Opus download lifecycle remains unchanged.

---

## 1. Exact Changed Files
- [lib/features/online/domain/audio_source_provider.dart](file:///C:/Users/advai/.gemini/antigravity/scratch/Music-Research/Looper/lib/features/online/domain/audio_source_provider.dart)
  - Added optional transfer metadata fields (`downloadedBytes`, `expectedBytes`, `etag`, `lastModified`) to `SourceDownloadResult`.
- [lib/features/online/data/open_subsonic_client.dart](file:///C:/Users/advai/.gemini/antigravity/scratch/Music-Research/Looper/lib/features/online/data/open_subsonic_client.dart)
  - Added `isPermanent` classification on `OpenSubsonicException` subclasses plus `OpenSubsonicStorageException`.
  - Added `ContentRangeHeader` parser (`bytes <start>-<end>/<total>` and `bytes */<total>`).
  - Extended `OpenSubsonicStreamResult` with `totalBytesOnDisk`, `expectedTotalBytes`, `etag`, `lastModified`, and `restartedFromZero`.
  - Upgraded `streamTrack()` with `Range: bytes=N-`, `If-Range` (strong `ETag` or `Last-Modified` fallback), `206` offset/`Content-Range`/`Content-Length`/representation checks, `200 OK` safe restart from byte 0 (`FileMode.write`), `416` complete-vs-restart handling, truncated response detection, prompt stream cancellation via `StreamSubscription`, and `onTransferMetadata` callbacks.
- [lib/features/online/data/open_subsonic_provider.dart](file:///C:/Users/advai/.gemini/antigravity/scratch/Music-Research/Looper/lib/features/online/data/open_subsonic_provider.dart)
  - Added `downloadResumable(...)` (with `download(...)` delegating to it) to pass `expectedEtag`, `expectedLastModified`, `expectedTotalBytes`, and `onTransferMetadata` to `OpenSubsonicClient.streamTrack(...)` and return updated transfer metadata in `SourceDownloadResult`.
- [lib/features/online/data/online_downloader.dart](file:///C:/Users/advai/.gemini/antigravity/scratch/Music-Research/Looper/lib/features/online/data/online_downloader.dart)
  - Updated `_executeDownload()` for persisted lossless jobs to reuse validated `partialPath` / `destinationPath`, compute `resumeFromByte` from actual `.partial` file length on disk, call `OpenSubsonicProvider.downloadResumable(...)`, persist `etag`/`lastModified`/`expectedBytes`/`downloadedBytes` via epoch-guarded `transitionLossless(...)`, and preserve `.partial` files after recoverable transfer interruptions while preserving Stage 5A.2 write-ahead `reconcilingLibrary` finalization.
- [test/http_flac_resume_test.dart](file:///C:/Users/advai/.gemini/antigravity/scratch/Music-Research/Looper/test/http_flac_resume_test.dart)
  - Added 10 local mock `HttpServer` tests covering `ContentRangeHeader`, `Range`/`If-Range`, `206`, `200`, `416`, `ETag`/`Last-Modified` changes, truncated connection drops + resume, cancellation, permanent vs recoverable errors, epoch protection, and full `FlacVerifier` verification after resumed download.

---

## 2. Transfer and Resume Protocol

1. **Offset & Path Resolution (`DownloadsNotifier._executeDownload`):**
   - For persisted lossless jobs, `_executeDownload` inspects the persisted `DownloadJob`. If `partialPath` passes `DownloadJobStore.isSafePartialPath(..., dir)` and `destinationPath` does not already exist, it reuses those paths; otherwise it allocates a fresh `resolveUniqueFile(dir, baseName)` path.
   - `resumeFromByte` is derived from `await partialFile.length()` (or `0` if absent), never trusting persisted counts blindly.
2. **Request Construction (`OpenSubsonicClient.streamTrack`):**
   - When `effectiveResumeFromByte > 0`, sets `Range: bytes=$effectiveResumeFromByte-`.
   - Sets `If-Range` to `expectedEtag` (when present and not a weak `W/` ETag), else falls back to `expectedLastModified`.
3. **Header & Representation Validation:**
   - Rejects non-audio `Content-Type`s (`text/html`, `application/json`, `text/plain`, etc.) and lossy audio `Content-Type`s when `requireFlac` is true.
   - On `206 Partial Content`, validates `Content-Range` starts at `effectiveResumeFromByte`, `Content-Length` (if present) equals `end - start + 1`, and `total` / `ETag` / `Last-Modified` match the prior representation before opening `partialFile` in `FileMode.append`.
   - On `200 OK` (including when `effectiveResumeFromByte > 0`), opens `partialFile` in `FileMode.write` to restart cleanly from byte `0` without ever appending a full response onto an existing `.partial` file.
   - Validates `fLaC` magic bytes on byte-0 transfers and on the combined prefix after resume, and detects truncated streams when `totalReceived != expectedStreamLength`.
4. **Metadata Persistence & Finalization:**
   - Persists `downloadedBytes`, `expectedBytes`, `etag`, and `lastModified` via epoch-guarded `transitionLossless(...)` during transfer and upon entering `DownloadJobStatus.verifying`.
   - Runs full `FlacVerifier.verifyFile(partialFile.path)` before entering the Stage 5A.2 write-ahead `reconcilingLibrary` -> rename -> `Song` upsert -> `completed` pipeline.

---

## 3. HTTP Status Handling Table

| HTTP Status | Condition / Validation | Action Taken |
| :--- | :--- | :--- |
| `200 OK` | `resumeFromByte == 0` | Open `.partial` with `FileMode.write`, validate `Content-Type` & `fLaC` magic bytes, stream to disk. |
| `200 OK` | `resumeFromByte > 0` (Range ignored or `If-Range` mismatch) | Restart safely from byte `0` with `FileMode.write` (`restartedFromZero = true`); never append onto existing `.partial`. |
| `206 Partial Content` | `resumeFromByte > 0`, `Content-Range` starts at `resumeFromByte`, `Content-Length` matches range length, `ETag`/`Last-Modified`/`total` unchanged | Open `.partial` with `FileMode.append` and append remaining bytes. |
| `206 Partial Content` | Missing/malformed `Content-Range`, wrong start offset, `Content-Length` mismatch, or changed `ETag`/`Last-Modified`/`total` | Drain response, refuse to append, leave existing `.partial` untouched, and throw recoverable error. |
| `416 Range Not Satisfiable` | `Content-Range: bytes */<total>` matches existing `.partial` length (`> 0`) and `fLaC` prefix | Treat transfer as complete (`bytesReceived = 0`, `totalBytesOnDisk = total`) so `FlacVerifier` verifies the file. |
| `416 Range Not Satisfiable` | Oversized/invalid `.partial` or missing `*/<total>` | Delete invalid `.partial` and restart once from byte `0` (`allow416Restart: false`). |
| `401` / `403` | Auth rejected | Permanent `OpenSubsonicAuthException` (`isPermanent: true`); clean up `.partial`. |
| `404` / `410` | Track missing | Permanent `OpenSubsonicNotFoundException` (`isPermanent: true`); clean up `.partial`. |
| `408` / `429` / `5xx` | Transient server/rate-limit error | Recoverable `OpenSubsonicHttpException` (`isPermanent: false`); preserve `.partial` for resume. |
| Other `4xx` | Client/request error | Permanent `OpenSubsonicHttpException` (`isPermanent: true`); clean up `.partial`. |

---

## 4. Cancellation and Failure Behaviour

- **Prompt Stream Cancellation:** `_consumeStreamWithCancellation` listens via `StreamSubscription` with a 25ms cancellation check and calls `sub.cancel()` immediately when `cancel.isCancelled` becomes `true`, throwing `DownloadCancelledException` without appending any further chunks.
- **Queue Isolation & Epoch Protection:** `cancel(id)` removes only the cancelled job from `_queue`/`_active` and pumps the next queued download. Stale async callbacks cannot overwrite a cancelled or newer epoch in `DownloadJobStore`.
- **Recoverable vs Permanent Failures:**
  - Recoverable failures (`SocketException`, `TimeoutException`, `http.ClientException`, `OpenSubsonicHttpException` with `isPermanent: false`, `OpenSubsonicStorageException`, truncated streams) preserve the `.partial` file on disk and record actual `downloadedBytes` on the `DownloadJob`.
  - Permanent failures (`OpenSubsonicAuthException`, `OpenSubsonicNotFoundException`, `OpenSubsonicFormatException`, `FlacIntegrityException`, non-retryable `4xx`) remove the `.partial` file (unless already in `reconcilingLibrary`) and never insert unverified or corrupt files into `Song`.

---

## 5. Verification Results & Test Names

### 5.1 `dart format` & `flutter analyze`
- `dart format` run on all 5 changed files (`audio_source_provider.dart`, `open_subsonic_client.dart`, `open_subsonic_provider.dart`, `online_downloader.dart`, `test/http_flac_resume_test.dart`).
- `flutter analyze`: `No issues found! (ran in 8.0s)`

### 5.2 Stage 5B Targeted Tests (`65 passed, 0 failed`)
Command: `flutter test test/http_flac_resume_test.dart test/open_subsonic_provider_test.dart test/download_job_store_test.dart test/isar_download_job_store_test.dart test/flac_verifier_test.dart`
- **`test/http_flac_resume_test.dart` (10 passed, 0 failed):**
  1. `ContentRangeHeader parser parses valid byte ranges and 416 unsatisfiable ranges`
  2. `Stage 5B HTTP Range Resume & Integrity sends Range and If-Range headers and completes valid 206 resume + full FLAC verification`
  3. `Stage 5B HTTP Range Resume & Integrity uses Last-Modified in If-Range when ETag is absent`
  4. `Stage 5B HTTP Range Resume & Integrity rejects incorrect Content-Range offset and inconsistent Content-Length without appending`
  5. `Stage 5B HTTP Range Resume & Integrity restarts safely from byte 0 when server returns 200 OK to Range request`
  6. `Stage 5B HTTP Range Resume & Integrity refuses to append when server returns 206 with changed ETag`
  7. `Stage 5B HTTP Range Resume & Integrity handles 416 Range Not Satisfiable for complete partial and oversized partial`
  8. `Stage 5B HTTP Range Resume & Integrity preserves partial file on truncated connection drop and resumes cleanly`
  9. `Stage 5B HTTP Range Resume & Integrity cancellation aborts active HTTP stream promptly without appending further bytes`
  10. `Stage 5B HTTP Range Resume & Integrity distinguishes permanent 401/404/lossy errors from recoverable 503 and preserves epoch protection`
- `test/open_subsonic_provider_test.dart`, `test/download_job_store_test.dart`, `test/isar_download_job_store_test.dart`, `test/flac_verifier_test.dart`: all passed (`+65` total).

### 5.3 Full Test Suite (`flutter test`)
- Result: **149 passed, 9 failed** (`01:34 +149 -9: Some tests failed.`)
- Comparison to established baseline (**121 passed / 9 pre-existing failures**):
  - **+28 new passing tests** across Stages 5A–5B (8 in `download_job_store_test.dart`, 10 in `isar_download_job_store_test.dart`, 10 in `http_flac_resume_test.dart`).
  - **0 new failures** introduced (all 9 failures are the pre-existing `home_skeletons_test.dart` x1, `queue_bottom_sheet_test.dart` x1, `fluid_player_horizontal_swipe_test.dart` x7).

---

## 6. Remaining Limitations
- Automatic retry/backoff scheduling after recoverable transfer failures is deferred to Stage 5C.
- Background execution via `WorkManager` / Android foreground service is deferred to Stage 5D.
- All Stage 5B HTTP tests ran against a local `dart:io` `HttpServer`; live Navidrome/OpenSubsonic server testing on Android remains to be verified in Stage 5E/manual QA.
