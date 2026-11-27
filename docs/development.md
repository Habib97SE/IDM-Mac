# Development

## Toolchain

- Xcode 27 / Swift 6.4, with Swift 6 strict concurrency
- macOS 14 deployment target
- Node.js 22 or later, for the extension's tests

The project is a Swift package with no `.xcodeproj`. Open `Package.swift` in Xcode to get a scheme per target.

## Commands

```sh
swift build                                   # debug build of everything
swift run IDMApp                              # run the app without a bundle
swift test                                    # all Swift tests
swift test --filter LiveServerTests           # one suite
swift test --filter "LiveServerTests/pauseAndResumeContinuesWithoutRestarting"   # one test
node --test BrowserExtension/tests/*.test.mjs # extension rules

swift format lint -r Sources Tests            # lint (.swift-format: 4 spaces, 140 columns)
swift format format -i -r Sources Tests       # auto-format

./Scripts/install-browser-bridge.sh           # install IDM.app + Chrome helper
./Scripts/uninstall-browser-bridge.sh
```

## Layout

| Path | What it is |
|---|---|
| `Sources/IDMCore` | Download engine: `Downloader`, `SegmentScheduler`, `HTTPClient`, `ServerProbe`, `PartFile`, `ResumeState` |
| `Sources/IDMApp` | SwiftUI app: `IDMApp` (scenes, menus), `DownloadManager`, `DownloadItem`, `FileCategory`, `AppSettings`, `Notifier`; views in `Views/` |
| `Sources/IDMBridge` | Browser ↔ app protocol: messages, Unix socket server and client, Native Messaging framing |
| `Sources/idm-native-host` | Helper executable that Chrome launches |
| `Sources/IDMTestServer` | Local HTTP/1.1 server for tests and benchmarks |
| `Sources/idm-bench` | Benchmark command-line tool |
| `Tests/IDMCoreTests` | Swift tests |
| `BrowserExtension/chrome` | Manifest V3 Chrome extension |
| `BrowserExtension/tests` | Node tests for the extension's decision rules |
| `Scripts` | Install and uninstall scripts for the browser integration |
| `docs` | This documentation |

## Tests

The Swift tests use Swift Testing (`@Test`, `#expect`), not XCTest. There are 46 of them, and they run in about 3 seconds without internet access.

| Suite | What it covers | How |
|---|---|---|
| `SegmentSchedulerTests` | Splitting, clamping after a split, minimum size, completion, `Content-Range` parsing | Direct calls on the scheduler |
| `AdaptiveSchedulerTests` | Speed-proportional splits, takeover of slow and stalled segments, resume ranges | `ManualClock`: the test sets the time |
| `DownloaderTests` | Reassembly, single-stream fallback, retry after a dropped connection, no overwriting (including two downloads finishing at once) | `MockServer`, a `URLProtocol` that serves data in memory |
| `LiveServerTests` | One connection per worker, takeover, file-change detection, pause and resume, probe reuse | Real TCP to `TestHTTPServer` |
| `BrowserHeaderTests` | Browser headers on every request, cookies removed on cross-host redirects | `TestHTTPServer` records request headers and can redirect `127.0.0.1` → `localhost` |
| `AppLibraryTests` | File categories, loading older `downloads.json` files, the queue limit, category folders and the move on completion, Remove + Trash | `@testable import IDMApp`; `DownloadManager(storeURL:defaults:startBridge: false)` with a temporary store and `UserDefaults` suite, against `TestHTTPServer` |
| `BridgeTests`, `BridgeRobustnessTests` | Socket round trip, permissions, single instance, message framing, surviving a client that hangs up | Sockets in `/tmp` (socket paths are limited to 104 bytes) |

`TestHTTPServer` generates file bytes from `(offset, version)`, so nothing has to be stored. Verify a downloaded file with `TestHTTPServer.firstMismatch(in:size:)`, and simulate a file changing on the server with `server.version = 2`.

The live tests depend on timing. They passed in repeated runs, but if one starts failing occasionally, look at its time limits before the code.

## Things that will bite you

- `URLResponse.suggestedFilename` invents extensions when there's no `Content-Disposition` header. Use `ServerProbe.filename`.
- Cutting off an HTTP/1.1 response (which happens after a split) closes that connection, so more TCP connections than workers is normal.
- Writing to a socket whose other end has hung up raises `SIGPIPE`, which kills the process. The bridge ignores the signal process-wide.
- On macOS, closing a listening socket doesn't wake a thread blocked in `accept()`. The bridge uses a dispatch source instead.
- Never print to the native helper's stdout. It is the message channel to Chrome.
- `swift run IDMApp` has no app bundle. The browser helper launches `~/Applications/IDM.app`, the installer's copy.
- The folder isn't a git repository yet.
