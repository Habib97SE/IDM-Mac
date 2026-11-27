# CLAUDE.md

This file provides guidance to Claude Code (claude.ai/code) when working with code in this repository.

## What this is

A native macOS download manager in the spirit of Internet Download Manager (IDM), written in Swift 6 with SwiftUI. It is fast because of how it downloads: parallel HTTP Range requests with **dynamic, speed-aware segmentation**. It cannot exceed the user's bandwidth, the server's total bandwidth, or a per-IP limit set by the server.

Human-facing documentation lives in `README.md` and `docs/` (architecture, browser-integration, benchmarks, development). When behavior, defaults, commands or benchmark numbers change, update the matching doc along with this file. The docs state the test count (46 Swift and 9 Node tests) and the measured results; re-measure with `idm-bench` instead of editing numbers by hand.

The repository is https://github.com/Habib97SE/IDM-Mac (branch `main`). Ask before committing or pushing.

## Commands

It is a Swift package with no `.xcodeproj` (open `Package.swift` in Xcode to get schemes). Toolchain: Xcode 27 / Swift 6.4, deployment target macOS 14.

```sh
swift build
swift run IDMApp                     # launch the SwiftUI app (unbundled executable)
swift test                           # all tests (Swift Testing, not XCTest); ~3 s, no network
swift test --filter AdaptiveSchedulerTests                                   # one suite
swift test --filter "LiveServerTests/pauseAndResumeContinuesWithoutRestarting" # one test
swift format lint -r Sources Tests   # config: .swift-format (4-space indent, 140 cols)
swift format format -i -r Sources Tests

# Benchmark (always build release): local throttled server, or --url for a real one
swift build -c release --product idm-bench
.build/release/idm-bench --size 40 --rate 2 --connections 4,8 --slow-every 2 --compare-splitting --runs 5
.build/release/idm-bench --url https://proof.ovh.net/files/10Mb.dat --connections 1,8

IDM_TRACE=1 .build/release/idm-bench ...   # log every split/takeover/release to stderr

node --test BrowserExtension/tests/*.test.mjs   # extension decision rules (Node ≥ 22)
./Scripts/install-browser-bridge.sh             # build + install IDM.app, native host, host manifests
./Scripts/uninstall-browser-bridge.sh
```

`~/Applications/IDM.app` is a **snapshot** made by the installer. After changing app or host code, run the installer again, otherwise Chrome keeps launching the old build. Reload the unpacked extension in `chrome://extensions` after editing `BrowserExtension/chrome`.

Measure engine changes with `idm-bench`, not intuition. Use `--runs` with "slow connection" scenarios: which connections are slow depends on connection order, and a single run can vary by about 50%. `--compare-splitting` runs the adaptive scheduler against plain halving (`DownloadOptions.adaptiveSplitting = false`).

## Layout

- `Sources/IDMCore`: the download engine. It must stay UI-free.
- `Sources/IDMApp`: the SwiftUI app. `DownloadManager` and `DownloadItem` are `@MainActor @Observable`. The download list is stored in `~/Library/Application Support/IDM/downloads.json`. Downloads that were running at quit come back paused; queued ones stay queued.
  - `IDMApp.swift`: scenes (library `Window`, progress and completion `WindowGroup(for: UUID.self)`, `Settings`, `MenuBarExtra`) and the Downloads menu. Commands get the table selection through `FocusedValues.selectedDownloads`.
  - `DownloadManager`: the queue (`pump()` keeps at most `maxConcurrent` engine tasks; "Download Now" ignores the limit; each run has a token so a stale task can't clobber a restarted one), batch actions, category routing, the bridge.
  - `FileCategory`: IDM's categories by extension. `AppSettings`/`SettingsKey`: UserDefaults keys shared by `@AppStorage` views and the manager.
  - Category folders: a known category at add time downloads straight into `<folder>/<Category>`; otherwise `autoCategorize` moves the finished file there.
  - `Notifier`: system notifications only in a bundled `.app` (`UNUserNotificationCenter` crashes without a bundle identifier), plus the optional "Download complete" window.
  - New `Record` fields must stay optional so older stores decode.
- `Sources/IDMBridge`: the browser ↔ app protocol. It contains `BridgeRequest`/`BridgeReply` (JSON shared with the extension), `BridgeServer`/`BridgeClient` (a Unix socket at `~/Library/Application Support/IDM/bridge.sock`), and `NativeMessaging` (Chrome's 4-byte length-prefixed stdio framing).
- `Sources/idm-native-host`: the helper Chrome launches. It relays to the app and starts the app with `open -b com.idm.mac` if it isn't running.
- `BrowserExtension/chrome`: the MV3 extension. `rules.js` holds pure decision logic and is tested with Node. `background.js` handles the Chrome APIs. `popup.*` contains settings, connection status and recent activity.
- `Scripts/`: the install and uninstall scripts for the browser integration.
- `Sources/IDMTestServer`: a loopback HTTP/1.1 server built on Network.framework, used by tests and the bench. It supports Range, If-Range and keep-alive, and can cap speed per connection or make every Nth connection slow (`slowConnectionEvery`). File bytes are a pure function of `(offset, version)`: verify a download with `TestHTTPServer.firstMismatch`, and simulate a changed file by setting `server.version`.
- `Sources/idm-bench`: the benchmark CLI.
- `Tests/IDMCoreTests`:
  - `AdaptiveSchedulerTests` drive the scheduler with a `ManualClock`.
  - `LiveServerTests` run over real TCP against `TestHTTPServer`, covering takeover, pause/resume and file-change detection.
  - `BrowserHeaderTests` (in `LiveServerTests.swift`) check header passthrough and cookie stripping on cross-host redirects. They use `TestHTTPServer.Configuration.crossHostRedirectPath` (a redirect from `127.0.0.1` to `localhost`) and `stats.requestHeaders`.
  - `BridgeTests` and `BridgeRobustnessTests` use sockets under `/tmp`, because `sun_path` is limited to 104 bytes and the Application Support path is too long for parallel tests.
  - `DownloaderTests` use `MockServer`, a `URLProtocol` with injectable dropped connections.
  - `AppLibraryTests` `@testable import IDMApp` and build `DownloadManager(storeURL:defaults:startBridge: false)` with a temp store and a `UserDefaults` suite.
- `docs/`, `README.md`: user and developer documentation (see above).

## Engine architecture (IDMCore)

Public API: `Downloader.download(from:to:fileName:headers:options:progress:)` and `resume(from:headers:options:progress:)` both return a `DownloadResult` (file URL, bytes, duration, TCP connections, protocols). `fileName` overrides the server-derived name. `headers` carries browser session headers and must be passed again on resume, because they aren't stored in the resume file.

The download flow:

1. **Probe** (`ServerProbe`): `GET` with `Range: bytes=0-0`.
   - `206` with a `Content-Range` total: ranges work. The probe also records `ETag` and `Last-Modified`.
   - `200`: ranges are ignored. The still-open probe body *becomes* the download (single stream, no second request).
   - `416`: an empty file. Falls back to a plain `GET`.
   - Every segment request goes to the probe's `finalURL` (after redirects).
2. **One `HTTPClient` per worker** (`HTTPClient.swift`). Each client owns its own `URLSession` with a data delegate. Sessions don't share connection pools, so N workers really get N TCP/QUIC connections. A single shared session would multiplex everything over one connection on HTTP/2 and HTTP/3; real servers often negotiate h3, as the bench shows. Bodies arrive as `Data` chunks through an `AsyncThrowingStream`. The client also gathers `URLSessionTaskMetrics`, which `DownloadResult.tcpConnections` and `httpProtocols` report. The probe's client becomes worker 0, so its connection is reused.
3. **`PartFile`**: hidden `.<name>.<id>.idmpart` next to the destination, preallocated, written with `pwrite` (safe to call concurrently).
4. **Workers** run in a task group. Each loops: `claim(after: previousSegment)`, then `fetchSegment`. If claim returns nil while `hasUnfinishedWork`, the worker sleeps 200 ms and asks again, because a slow segment may become worth taking over. The parent cancels the group as soon as `scheduler.isComplete`, so those polling workers never delay completion.

### SegmentScheduler (actor): the core

Ranges are half-open `[start, end)`. Each segment has three frontiers: `position` (reserved), `written` (committed to disk), and `end` (which shrinks when the segment is split).

- **Claiming**: an unassigned unfinished segment is handed out first (for example after a resume). Otherwise an active segment is split.
  - When no speeds are known (startup), or `adaptive == false`, the largest segment is halved.
  - In adaptive mode, segments are ranked by ETA = `remaining / speed` and the latest-finishing one is split. The split is proportional to speeds, so the newcomer takes `newSpeed / (oldSpeed + newSpeed)` of the remainder.
  - **Takeover**: if a segment's *measured* speed is below `takeoverRatio` (0.3) × the newcomer's and the move pays off after connection setup, the newcomer takes the *entire* remainder.
- **Speed estimates**:
  - Per segment, the speed is measured over a 3 s window against *now*, so a stalled connection's speed decays with no new data. It's unknown for the first 1 s after assignment.
  - A newcomer's expected speed is its own `finalSpeed` from its previous segment (hence `claim(after:)`). Slow connections therefore get small shares, and if that share would fall below `minimumSplitSize` they get nothing. Without a previous segment, the mean of active segments is used.
  - A segment with no measurement yet is assumed to run at its owner's prior speed (`expectedSpeed`).
- **Reserve → write → commit**: a worker never writes without calling `reserve(id, count:)` first. `reserve` advances `position`, clamps the count to the current `end`, and returns `remaining`. After the `pwrite`, the worker calls `commit(id, upTo:)`. When `remaining` hits 0 the worker drops its stream and claims again. Reserve-then-write is safe because later split points are always ≥ `position`.
- `isComplete` means `written == end` for every segment. `durableRanges()` (built from `written`) is what gets persisted.
- Workers flush on 256 KB **or** 200 ms. The time trigger makes slow connections notice a takeover promptly, and it is also when speed samples are taken.

### Integrity and resume

- **If-Range**: every segment request sends `If-Range` with the strong ETag, or Last-Modified when the ETag is weak or missing.
  - A `200` reply to such a request, a different `Content-Range` total, or a different `ETag` means `DownloadError.fileChanged`. That error is fatal and deletes the partial file.
  - A `200` reply when no validator was sent means `rangeNotHonored`.
- **Resume state** (`ResumeState`): JSON `.<name>.<id>.idmstate` next to the part file. It is saved before the workers start and then every `persistInterval` (1 s). Order matters: snapshot `durableRanges`, then `fsync` the part file, then write the JSON.
  - Cancelling the download task is a **pause**: state is saved, files are kept, and `DownloadProgress.resumeFile` points to the state file.
  - `resume(from:)` re-probes the original URL, checks it with `ResumeState.matches`, and continues from the saved ranges.
  - `Downloader.discardPartialDownload(resumeFile:)` deletes both files.
  - Errors with `DownloadError.preservesPartial == false` delete the files immediately.
  - Single-stream (rangeless) downloads can't resume, and their partial file is always deleted.
- **Retries**: `URLError` (except `.cancelled`), `connectionClosedEarly` and HTTP 408/429/5xx are retried from the segment's current position with backoff. A stalled connection fails through the 15 s `timeoutIntervalForRequest` and is retried the same way.
- **Progress** is reported every 250 ms. Each update hops to the main actor through its own `Task`, so updates may arrive out of order or after completion. `DownloadItem.apply` therefore ignores updates unless the state is `.downloading`.

## Browser integration

The flow:

1. `chrome.downloads.onCreated` fires for every download: link clicks, redirects, script-initiated downloads and "Save link as". This is more reliable than watching clicks.
2. `rules.decide()` checks the enable switch, http(s) only, the minimum size, and then the file type. The browser's filename extension is authoritative. A URL extension only counts as a positive hint. Otherwise the MIME type decides (video, audio, archives, octet-stream).
3. The extension **pauses** Chrome's download and calls `sendNativeMessage("com.idm.bridge", {url, cookies, referrer, userAgent, fileName, …})`.
4. Chrome starts `idm-native-host`, which connects to the app's socket.
5. The app replies `accepted`. Chrome's download is then cancelled and erased. On any failure it is **resumed**, so the user never loses a download.

- **Extension ID**: the `key` in `manifest.json` (public key only) pins the ID to `hcicodcgnlplfjacbnbkpcdkofdfiacp`. The installer derives the ID from that key for `allowed_origins`. Changing the key breaks the host manifest until the installer is rerun.
- **Credentials**: the extension sends a ready-made `Cookie` header, including HttpOnly cookies, for `finalUrl`.
  - `HTTPClient` sends `Cookie`/`Authorization` only to the download URL's own host (`credentialHost`). It strips them when a redirect changes host, and it sets `httpShouldHandleCookies = false` so URLSession's cookie store doesn't interfere.
  - Headers are kept per item in the app's `downloads.json`, which is mode 0600 and re-applied after every atomic write. They are deliberately **not** stored in the `.idmstate` file next to the download. `resume(from:headers:)` takes them again.
- **Socket security**: the socket is mode 0600 and `getpeereid` must match the app's uid. Never replace it with a localhost TCP port, because any web page could reach that.
- `ping` requests never launch the app (the popup uses them for status). `download` requests do.

## Gotchas

- `URLResponse.suggestedFilename` adds a MIME-derived extension when there's no `Content-Disposition` header (`video.mp4` becomes `video.mp4.txt`). `ServerProbe.filename` handles this.
- Cutting an HTTP/1.1 response short (when a split moves a segment's end) kills that TCP connection, and the next request opens a new one. That is why the bench's TCP count grows in uneven scenarios.
- Finished part files are renamed with `Downloader.moveToUniqueDestination` (`renamex_np` with `RENAME_EXCL`, trying `name (1).ext`, … on `EEXIST`). A check-then-`moveItem` lets two downloads of the same name that finish together overwrite each other, since `rename(2)` replaces silently.
- **SIGPIPE**: writing to a bridge peer that has hung up would kill the process. `BridgeServer.start()` and the host call `signal(SIGPIPE, SIG_IGN)`, because `SO_NOSIGPIPE` alone did not prevent it in tests.
- **accept()**: on macOS, closing a listening socket doesn't wake a thread blocked in `accept()`. `BridgeServer` uses a non-blocking fd with a `DispatchSourceRead`, and accepted fds must be switched back to blocking.
- **Native host stdout** is the protocol channel. Anything printed there corrupts the message stream, so diagnostics go to stderr, which Chrome logs.
- `swift run` produces an executable with no app bundle. `AppDelegate` sets the activation policy to `.regular` so the window can take focus. There is no Info.plist, entitlements, or sandbox yet.

## Not yet implemented

- The probe is not retried, and `Retry-After` is ignored. Real servers, such as proof.ovh.net, do send 429 replies.
- Adaptive connection count (ramping up, and backing off on 429/503).
- Browser integration gaps:
  - No Safari extension.
  - No way to bypass IDM for a single download, such as IDM's Alt-click; the popup switch is all-or-nothing.
  - POST-initiated downloads can't be reproduced, because the downloads API doesn't expose the method or body.
  - Partitioned (CHIPS) cookies aren't sent.
- A proper Xcode app target (icon, signing, notarization). The installer's bundle is minimal and ad-hoc signed.
- Speed limits and a time-based scheduler for the queue.
