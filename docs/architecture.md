# Architecture

The project has three layers. They depend only downwards:

```
IDMApp (SwiftUI)  ──►  IDMCore (engine)        idm-native-host ──► IDMBridge
      │                                                               ▲
      └──────────────────── IDMBridge (socket server) ◄───────────────┘
```

- **IDMCore** downloads files. It has no UI code and is tested on its own.
- **IDMApp** is the SwiftUI app. It owns the list of downloads and runs the engine.
- **IDMBridge** is the channel from the browser to the app (see [browser-integration.md](browser-integration.md)).

## Download flow

```
Downloader.download(from:to:)
  1. Probe      GET Range: bytes=0-0  → size, range support, ETag, final URL
  2. Part file  hidden .<name>.<id>.idmpart, preallocated to the full size
  3. Workers    N tasks, each with its own HTTPClient (own URLSession)
                 loop: claim a segment from the scheduler → stream its range → write
  4. Finish     rename the part file to its final name, delete the resume state
```

### 1. Probe (`ServerProbe`)

The first request asks for a single byte. The reply decides the strategy:

| Reply | Meaning | Strategy |
|---|---|---|
| `206` with `Content-Range: bytes 0-0/<total>` | Ranges work, size known | Segmented download |
| `200` | Server ignores ranges | Single stream. The probe's open body *is* the download, so no second request is made |
| `416` | Usually an empty file | Plain `GET` |

The probe also records the URL after redirects (all segment requests go there directly), the `ETag` and `Last-Modified` validators, and the file name. The name comes from `Content-Disposition` if present, otherwise the URL. `URLResponse.suggestedFilename` is not used without that header, because it adds bogus extensions such as `video.mp4.txt`.

### 2. Connections (`HTTPClient`)

Each worker gets its own `HTTPClient`, which wraps its own `URLSession`. Sessions don't share connection pools, so 8 workers really open 8 connections. With one shared session, HTTP/2 and HTTP/3 servers would multiplex every request over a single connection, losing the benefit of parallel downloading on servers that throttle per connection.

Data arrives through a `URLSessionDataDelegate` in chunks, not byte by byte. The client also records which local ports and protocols were used, so the benchmark can report real connection counts.

Browser headers (cookies, referrer, user agent) are added to every request. `Cookie` and `Authorization` are only sent to the original host, and are removed if a redirect moves to another host.

### 3. Writing (`PartFile`)

The part file is created at full size up front. Workers write to their own offsets with `pwrite`, which is safe to call from many threads at once. Before resume state is saved, the file is `fsync`ed so the state never claims bytes that aren't on disk.

## The segment scheduler

`SegmentScheduler` is an actor that owns the table of segments for one download. It is the core of the design.

### Segments

Each segment covers a half-open byte range `[start, end)` and has three markers:

```
start ──── written ──── position ──────────── end
       on disk      reserved, being      still needed
                    written now
```

- `position` advances when a worker **reserves** bytes before writing them.
- `written` advances when the worker **commits** after the write succeeds.
- `end` moves backwards when the segment is **split**.

A worker never writes without reserving first. `reserve` clamps the byte count to the segment's *current* end, so a worker whose segment was just split writes only up to the new end, then stops and asks for more work. Splits always happen at or after `position`, so reserved bytes are never handed to two workers.

### Handing out work: `claim(after:)`

When a worker needs work:

1. **An unassigned segment** (for example one restored from a resume) is handed out first.
2. **At startup**, before any speed is known, the largest segment is cut in half. With 8 workers this gives 8 equal parts.
3. **Once speeds are measured** (adaptive mode, the default):
   - Segments are ranked by estimated time to finish, `remaining ÷ speed`, and the one that will finish **last** is split.
   - The newcomer gets a share proportional to its speed: `newSpeed ÷ (oldSpeed + newSpeed)` of the remainder, so both should finish together.
   - **Takeover:** if a segment's speed is below 30% of the newcomer's, and switching pays off even after the cost of opening a connection, the newcomer takes the *whole* remainder. The slow connection notices within 200 ms and stops.
   - No part is ever smaller than `minimumSplitSize` (512 KiB).

The newcomer's speed comes from the segment it just finished (`claim(after: previousSegment)`). A slow connection therefore gets a small share or none, instead of grabbing half of a fast connection's work.

If `claim` returns nothing while work is still unfinished, the worker waits 200 ms and asks again, because a slow segment may become worth taking over. When every byte is written, the download stops all waiting workers at once.

`DownloadOptions(adaptiveSplitting: false)` switches to plain halving of the largest segment, which is the basic approach described for IDM. It is kept for benchmark comparisons.

### Measuring speed

- Each segment keeps position samples at least 100 ms apart, over a 3-second window.
- Speed is measured up to **now**, not up to the last sample. A connection that stops receiving data therefore sees its speed fall toward zero and becomes a takeover candidate.
- A segment's speed is unknown for its first second. Until then, its owner's speed on its previous segment is used as an estimate.
- Workers write to disk every 256 KiB **or** every 200 ms, whichever comes first. That keeps samples fresh for slow connections and makes them notice a takeover quickly.

## Integrity, resume and retries

### File-change protection

Every segment request carries `If-Range` with the strong ETag from the probe (or `Last-Modified` if the ETag is weak or missing). If the file changed on the server, the server sends the whole new file with `200` instead of `206`. The download then stops with `fileChanged` and deletes the partial file. A different total size in `Content-Range` or a different `ETag` in a reply has the same effect.

### Resume state

The engine saves `.<name>.<id>.idmstate` (JSON) next to the part file. It holds the original URL, the file name, the size, the validators and the written ranges of every segment. Cookies are deliberately **not** stored there, because that file sits in your Downloads folder.

The save order is: copy the written ranges from the scheduler, `fsync` the part file, then write the JSON. The state can then only under-report what's on disk, never over-report.

| Action | What happens to the files |
|---|---|
| Cancel the download task (the app's **Pause**) | State saved, part and state files kept |
| `Downloader.resume(from:headers:)` | Re-probes the URL. If it's the same file, continues from the saved ranges; otherwise `fileChanged` and the files are deleted |
| `Downloader.discardPartialDownload(resumeFile:)` (the app's **Cancel**) | Both files deleted |
| Network errors after retries | Files kept, so a later resume can continue |
| `fileChanged`, `rangeNotHonored`, `unexpectedContentRange` | Files deleted |
| Single-stream downloads (no range support) | Can't resume; the part file is always deleted on failure |

### Retries

Network errors, connections closed early, and HTTP 408, 429 and 5xx are retried from the segment's current position, waiting 0.5 s, then 1 s, 1.5 s and so on. The failure count resets whenever a retry makes progress. After 5 retries in a row without progress, the download fails. A connection that receives nothing for 15 seconds times out and is retried the same way.

## The app (`IDMApp`)

- `DownloadManager` (`@MainActor @Observable`) owns the list of downloads, starts one engine task per download, and runs the browser bridge server.
- `DownloadManager` also runs the **queue**. `pump()` starts queued downloads, oldest first, while fewer than *Simultaneous downloads* (3 by default) have an engine task. It runs after every add, finish, pause and cancel. "Download Now" and browser hand-offs (by default) start at once and ignore the limit. Stopping the queue only stops new starts. Each run carries a token, so a finished task can't overwrite a run that replaced it after a cancel.
- `DownloadItem` holds one download's state: queued, downloading, paused, completed, failed or cancelled. It also holds progress, speed (smoothed), time left, segments, the resume file, the target folder and history (date added, last try, completion date, time spent).
- **Category folders** (`FileCategory`, `AppSettings.folder(for:)`): when the category can be told from the browser's file name or the URL's extension, the engine downloads straight into `<download folder>/<Category>`. Otherwise the item is marked `autoCategorize`, and the finished file is moved there with `Downloader.moveToUniqueDestination`.
- `Notifier` posts system notifications only when running as a bundled `.app` (`UNUserNotificationCenter` needs a bundle identifier). It can also open the "Download complete" window.
- Settings live in `UserDefaults`; `SettingsKey` holds the keys and `AppSettings` reads them outside views.
- The list is saved to `~/Library/Application Support/IDM/downloads.json`, readable only by you because it can contain browser cookies. On launch, downloads that were running come back as **paused**, or as failed if their partial file is gone.
- Progress arrives every 250 ms. Updates can arrive late, so updates for a download that is no longer running are ignored.

### UI

- **Library window**: a `NavigationSplitView`.
  - Sidebar: All, Downloading, Queued, Unfinished, Finished, then one entry per file category, each with a count.
  - Table: file name with icon, size, status (a slim segment bar and percentage while unfinished), speed, time left, date added, last try. Columns sort, resize and can be hidden. Search filters by name and address.
  - Double-click or Return opens a finished file, or the progress window otherwise. Delete removes, with an option to move finished files to the Trash.
  - Toolbar: Add URL, Resume, Pause, Pause All, Delete, Start/Stop Queue, Open Download Folder, Inspector (⌥⌘I). A status bar shows running and queued counts and the total speed.
  - Inspector: source address, referrer, save folder, size, resumability, dates, time spent, average speed, error.
- **Progress window** (one per download): IDM's dialog with address, status, size, rate, time left, a large segment bar, a table of connections, and Pause/Resume/Cancel/Open.
- **Add sheet** (⌘N): address (filled in from the clipboard), file name, category, save folder, connections; warns when the address is already in the library. "Download Now" or "Add to Queue".
- **Downloads menu**: Resume ⌘R, Pause ⌘., Add to Queue, Resume All ⇧⌘R, Pause All ⇧⌘., Start/Stop Queue, Remove Finished.
- **Settings** (⌘,): download folder, connections, simultaneous downloads, queue on launch, browser downloads start now or queue; category folders; notifications; browser bridge status.
- **Menu bar item** with running and queued downloads. The app keeps running there after its window closes while downloads are active or queued.
