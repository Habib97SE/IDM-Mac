# Browser integration

Chrome and other Chromium-based browsers can hand downloads to IDM automatically, the way IDM does on Windows.

## How a download gets to IDM

```
You click a link
  → Chrome starts a download
  → extension (background.js): should IDM take this?  (rules.js)
  → yes: pause Chrome's download, collect cookies, referrer, user agent, file name
  → chrome.runtime.sendNativeMessage("com.idm.bridge", …)
  → Chrome launches idm-native-host
  → host connects to the app's socket (starting IDM.app first if needed)
  → app adds the download and replies "accepted"
  → extension cancels and removes Chrome's copy
```

If anything fails (the app is missing, it declines, or there is an error), the extension **resumes** Chrome's own download, so you never lose one.

The extension listens for `chrome.downloads.onCreated` rather than watching clicks. That catches every way a download can start: link clicks, links that redirect to a file, downloads started by page scripts, and "Save link as".

## Which downloads are taken over

`BrowserExtension/chrome/rules.js` decides, in this order:

1. **Off switch** in the popup. When off, nothing is taken over.
2. **Only `http` and `https`.** `blob:`, `data:` and `file:` downloads exist only inside the browser, so they stay there.
3. **Downloads IDM's own extension started** are ignored, as are downloads that are no longer in progress.
4. **Minimum size** (popup setting, default off). A file of unknown size is not treated as small.
5. **File type:**
   - The extension of the file name Chrome chose decides when there is one. `page.html` is never taken, even if the URL ends in `.zip`.
   - Otherwise a URL ending in a listed extension counts as a match.
   - Otherwise the MIME type decides. Video, audio, common archive and installer types, PDF, and `application/octet-stream` are taken.

The default extension list covers archives (zip, rar, 7z, tar, gz, dmg, iso…), installers (pkg, exe, msi, apk…), video, audio, pdf and epub. You can edit it in the popup.

Right-clicking a link, video, audio or image also offers **Download with IDM**, which sends it whatever its type.

## Installing

```sh
./Scripts/install-browser-bridge.sh
```

The installer:

1. Builds release binaries.
2. Creates `~/Applications/IDM.app`, a minimal ad-hoc-signed bundle with bundle ID `com.idm.mac`, and registers it with Launch Services so `open -b com.idm.mac` can start it.
3. Copies the helper to `~/Library/Application Support/IDM/bin/idm-native-host`.
4. Writes `com.idm.bridge.json` into the `NativeMessagingHosts` folder of each Chromium-based browser it finds: Chrome (stable, beta, dev, canary, for Testing), Chromium, Brave, Edge and Vivaldi. The file lists the helper's path and the only extension allowed to use it.

Then load the extension in Chrome:

1. Open `chrome://extensions` and turn on **Developer mode**.
2. Click **Load unpacked** and choose `BrowserExtension/chrome`.
3. The extension ID must be `hcicodcgnlplfjacbnbkpcdkofdfiacp`.

The ID is fixed by the public `key` in `manifest.json`, and the installer derives the same ID from that key. If you replace the key, run the installer again.

**After changing code:** `IDM.app` is a copy. Rerun the installer after changing the app or helper, and click reload on the extension after editing its files.

**Uninstalling:** `./Scripts/uninstall-browser-bridge.sh` removes the app, the helper and the host files. Your download list and downloaded files are kept. Remove the extension from `chrome://extensions`.

## The popup

- **Take over downloads:** the on/off switch.
- **Connection status:**
  - "Connected to IDM": the app is running.
  - "IDM isn't running": the helper works and will start the app on the next download.
  - "Bridge not installed": Chrome couldn't find the helper.
- **File types** and **Ignore files smaller than**. These settings sync with your Chrome profile.
- **Recent activity:** the last 8 hand-offs, refusals and errors.

## Security

- **No network port.** The app listens on a Unix socket at `~/Library/Application Support/IDM/bridge.sock`. The socket file is readable and writable only by you, and the app also checks that each connecting process belongs to your user account. A localhost web port was ruled out because any website could send requests to it.
- **Only this extension** may launch the helper (`allowed_origins` in the host file).
- **Cookies** go only to the download's own host and are removed if a redirect leads elsewhere. They are kept in `downloads.json` (readable only by you) so paused downloads can resume, and never in the resume files in your Downloads folder.
- A status check (`ping`) never launches the app. Only a real download does.

## Message format

Chrome talks to the helper over stdin/stdout. Each message is a 4-byte little-endian length followed by that many bytes of JSON. The helper forwards the request as a single line of JSON over the socket and relays the one-line reply.

Request (`BridgeRequest`):

```json
{
  "type": "download",
  "url": "https://example.com/file.zip",
  "fileName": "file.zip",
  "referrer": "https://example.com/downloads",
  "userAgent": "Mozilla/5.0 …",
  "cookies": "session=…; other=…",
  "mime": "application/zip",
  "totalBytes": 104857600
}
```

`type` is either `"download"` or `"ping"`. Every other field is optional.

Reply (`BridgeReply`): `{"accepted": true}` or `{"accepted": false, "error": "…"}`.

## Troubleshooting

| Symptom | Likely cause | Fix |
|---|---|---|
| Popup says "Bridge not installed"; activity shows "Specified native messaging host not found" | Host file missing for this browser | Run the installer again, then restart the browser |
| Activity shows "Access to the specified native messaging host is forbidden" | Extension ID doesn't match the host file | Check the ID on `chrome://extensions`; rerun the installer |
| Downloads aren't taken over, nothing in activity | Switch off, or file type not in the list | Check the popup settings |
| Activity shows "The IDM app is not installed" | `IDM.app` missing or not registered | Rerun the installer |
| Old app behavior after code changes | `IDM.app` is a snapshot | Rerun the installer |
| Download fails with HTTP 403 in IDM | The site needs something the extension can't pass on, such as a form submission or partitioned cookies | Turn takeover off for that download |

The helper writes diagnostics to stderr, which Chrome includes in its log when started with `--enable-logging --v=1`.

## Limitations

- Downloads that a page starts by submitting a form can't be reproduced, because the downloads API doesn't expose the request method or body.
- Partitioned (CHIPS) cookies aren't sent.
- There's no way yet to skip IDM for a single download (IDM's Alt-click). Use the switch.
- There's no Safari extension. Safari's extension API has no downloads interface, so it would have to work by catching link clicks instead.
