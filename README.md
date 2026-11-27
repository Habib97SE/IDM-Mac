# IDM for Mac

A free, open-source download manager for macOS, inspired by Internet Download Manager (IDM) on Windows. It is a native app written in Swift 6 and SwiftUI, and it comes with a Chrome extension that hands your browser downloads over to it.

> This is an independent project. It is not affiliated with or endorsed by Tonec Inc., the makers of Internet Download Manager.

## Why use it?

It doesn't make your internet connection faster. It changes **how** a file is downloaded: the file is split into pieces that download in parallel over several connections, and the work is rebalanced on the fly so no connection sits idle. This helps most with servers that limit the speed of each connection, which is common. It can't go faster than your own bandwidth, the server's total bandwidth, or a per-IP limit set by the server.

## Features

- **Parallel segmented downloads**, 1–32 connections per download (8 by default).
- **Speed-aware splitting.** When a connection becomes free, it takes over part of the piece that will finish *last*. Stalled or very slow connections have their whole remaining range taken over.
- **Pause and resume**, even after quitting the app or a crash. Progress is saved to disk every second.
- **Corruption protection.** If the file changes on the server mid-download, the download stops instead of mixing two versions.
- **Automatic retries** of a failed piece from its last written byte.
- **Chrome integration.** Downloads in Chrome, Brave, Edge, Vivaldi and other Chromium browsers are handed to the app together with your cookies, so downloads that need a login keep working. There is also a **Download with IDM** item in the right-click menu.
- **An IDM-style library**: statuses (Downloading, Queued, Unfinished, Finished), file categories (Compressed, Documents, Music, Programs, Video, Images), search, sorting, and a progress window with one row per connection.
- **A download queue** that runs a set number of downloads at a time (3 by default).
- **Category folders**: videos go to `~/Downloads/Video`, archives to `~/Downloads/Compressed`, and so on.
- **Notifications**, a menu bar item with running downloads, and a Dock badge.

## Requirements

- macOS 14 (Sonoma) or later, on Apple silicon or Intel.
- **Xcode 27** or later, to build the app. Install it from the Mac App Store, open it once to accept the license, and make sure it is the active developer directory:

  ```sh
  sudo xcode-select -s /Applications/Xcode.app
  swift --version    # should print Swift 6.4 or later
  ```

- Optional: Google Chrome or another Chromium-based browser, for browser integration.

There is no prebuilt download yet, because the app isn't signed or notarized. You build it yourself on your Mac. It takes a couple of minutes.

## Installation

### 1. Get the code

```sh
git clone https://github.com/Habib97SE/IDM-Mac.git
cd IDM-Mac
```

Keep this folder after installing. Chrome loads the extension directly from it.

### 2. Build and install the app

```sh
./Scripts/install-browser-bridge.sh
```

This script:

- builds the app in release mode and installs it as `~/Applications/IDM.app`;
- installs a small helper that lets Chrome talk to the app (`~/Library/Application Support/IDM/bin/idm-native-host`);
- registers that helper with every Chromium-based browser it finds (Chrome, Chrome Beta/Dev/Canary, Chromium, Brave, Edge, Vivaldi).

Everything is installed for your user only. It needs no `sudo` and changes nothing system-wide.

Open the app from `~/Applications/IDM.app`, or with Spotlight (search for "IDM"). You can drag it to the Dock to keep it there.

### 3. Add the Chrome extension (optional)

Chrome only lets you load an extension that isn't from the Chrome Web Store by hand:

1. Open `chrome://extensions` (or `brave://extensions`, `edge://extensions`, …).
2. Turn on **Developer mode** (top right).
3. Click **Load unpacked** and choose the `BrowserExtension/chrome` folder inside the cloned repository.
4. Check that the extension ID is `hcicodcgnlplfjacbnbkpcdkofdfiacp`. The installer prints the same ID.
5. Pin the extension and click its icon. Once IDM is running, it says **Connected to IDM**.

Now click a download link, for example a `.zip`, `.dmg` or video file. Chrome's download is cancelled and IDM takes it over. If anything goes wrong, Chrome's own download is resumed, so you never lose a download.

## Using IDM

### Adding a download

- **From the browser:** click any download link, or right-click a link and choose **Download with IDM**.
- **By hand:** press **⌘N** and paste a URL. A URL already on your clipboard is filled in for you. Choose a category, folder and number of connections, then click **Download Now** or **Add to Queue**.

### Keyboard shortcuts

| Shortcut | Action |
|---|---|
| ⌘N | New download |
| ⌘R | Resume the selected downloads |
| ⌘. | Pause the selected downloads |
| ⇧⌘R | Resume all |
| ⇧⌘. | Pause all |
| ⌘, | Settings |

The **Downloads** menu also has *Add to Queue*, *Start/Stop Queue* and *Remove Finished from List*.

### Settings

Open **IDM ▸ Settings** (⌘,):

- **General:** the download folder, connections per download, simultaneous downloads, whether the queue starts when IDM opens, and whether browser downloads start immediately or join the queue.
- **Categories:** turn category folders on or off and choose the folder for each category.
- **Notifications:** notifications for completed and failed downloads, and an optional "Download complete" window.
- **Browser:** the Chrome extension's connection status.

### The extension popup

Click the extension icon to:

- switch download takeover on or off;
- edit which file types are taken over (archives, installers, video, audio, PDF and more by default);
- ignore files smaller than a given size;
- see whether the app is connected, and the most recent handed-over downloads.

### Tips

- **Pausing is safe.** A paused or unfinished download keeps its progress in a hidden `.idmpart` file next to the destination. Downloads that were running when you quit IDM come back paused.
- **More connections isn't always better.** 8 is a good default. Some servers limit how many connections one IP may open, or answer with errors when there are too many.
- To let Chrome handle a single download itself, turn takeover off in the popup, download the file, and turn takeover on again.

## Updating

```sh
cd IDM-Mac
git pull
./Scripts/install-browser-bridge.sh
```

Then click the reload icon on the extension's card in `chrome://extensions`. The installed `IDM.app` is a copy made by the installer, so you need to run the installer again after every update.

## Uninstalling

```sh
./Scripts/uninstall-browser-bridge.sh
```

This removes `IDM.app`, the helper and its browser registrations. Then remove the extension in `chrome://extensions`. Your download list is kept in `~/Library/Application Support/IDM/`; delete that folder too if you want to remove everything.

## Troubleshooting

| Problem | Fix |
|---|---|
| The popup says "Bridge not installed" | Run `./Scripts/install-browser-bridge.sh` again, then restart the browser. |
| "Access to the specified native messaging host is forbidden" | The extension ID doesn't match. Check it on `chrome://extensions` and run the installer again. |
| Downloads aren't taken over | Check that takeover is on in the popup and that the file type is in its list. |
| A download fails with HTTP 403 in IDM | The site needs something the extension can't pass on, such as a form submission. Turn takeover off and download that file in the browser. |
| `swift build` fails with a language or tools version error | Install Xcode 27 or later and select it with `sudo xcode-select -s /Applications/Xcode.app`. |
| Notifications don't appear | They only work in the installed `IDM.app`, not with `swift run IDMApp`. Also check **System Settings ▸ Notifications ▸ IDM**. |

More details are in [docs/browser-integration.md](docs/browser-integration.md#troubleshooting).

## Privacy and security

- IDM has no accounts, analytics or telemetry. It only connects to the servers you download from.
- The extension sends the download's URL, the cookies for that site, the referring page and the browser's user agent to the app, so that downloads needing a login keep working. That data only travels between Chrome and the app on your Mac, over a Unix socket that only your user can open.
- Cookies are sent only to the download's own host and are dropped when a redirect goes to another host. They are saved in your download list (`~/Library/Application Support/IDM/downloads.json`, readable only by your user) so that downloads can be resumed. Remove a download from the list to delete its saved cookies.

See [docs/browser-integration.md](docs/browser-integration.md#security) for the details.

## Limitations

- No Safari or Firefox extension yet.
- Downloads that a page starts by submitting a form can't be taken over.
- No speed limits or scheduled start times yet.
- The number of connections is fixed per download and doesn't adapt to the server.
- The app is unsigned and is built on your own Mac. A signed, notarized release is planned.

## For developers

```sh
swift build
swift test                 # 46 tests, about 3 s, no network needed
swift run IDMApp           # run the app straight from the build
node --test BrowserExtension/tests/*.test.mjs   # extension tests (Node 22+)
```

| Document | Contents |
|---|---|
| [docs/architecture.md](docs/architecture.md) | How the download engine, scheduler, resume and app fit together |
| [docs/browser-integration.md](docs/browser-integration.md) | The Chrome extension, the native helper, security and troubleshooting |
| [docs/benchmarks.md](docs/benchmarks.md) | The benchmark tool and measured results |
| [docs/development.md](docs/development.md) | Building, testing, linting and the project layout |

Contributions are welcome. Please open an issue to discuss larger changes first, and run `swift test` and `swift format lint -r Sources Tests` before sending a pull request.

## License

<!-- TODO: choose a license (for example MIT) and add a LICENSE file. -->
No license has been chosen yet.
