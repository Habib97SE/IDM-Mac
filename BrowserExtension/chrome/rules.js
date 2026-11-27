// Pure decision logic for which browser downloads IDM takes over.
// No chrome.* APIs here, so it runs under Node for tests (BrowserExtension/tests).

export const DEFAULT_SETTINGS = Object.freeze({
  enabled: true,
  extensions:
    "zip rar 7z tar gz tgz bz2 xz dmg pkg iso img exe msi apk deb rpm jar " +
    "mp4 mkv avi mov wmv flv webm m4v mpg mpeg mp3 m4a flac wav aac ogg opus pdf epub bin",
  minSizeKB: 0,
});

const TAKEOVER_MIME_PREFIXES = ["video/", "audio/"];
const TAKEOVER_MIMES = new Set([
  "application/zip",
  "application/x-zip-compressed",
  "application/x-rar-compressed",
  "application/vnd.rar",
  "application/x-7z-compressed",
  "application/gzip",
  "application/x-gzip",
  "application/x-tar",
  "application/x-bzip2",
  "application/x-xz",
  "application/x-apple-diskimage",
  "application/x-iso9660-image",
  "application/x-msdownload",
  "application/vnd.android.package-archive",
  "application/java-archive",
  "application/pdf",
  "application/epub+zip",
  "application/octet-stream",
]);

export function parseExtensions(text) {
  return new Set(
    String(text ?? "")
      .toLowerCase()
      .split(/[\s,;]+/)
      .map((ext) => ext.replace(/^\*?\./, ""))
      .filter(Boolean),
  );
}

/** Last path component of a local path or URL path ("C:\a\b.zip" → "b.zip"). */
export function baseName(path) {
  return String(path ?? "").split(/[\\/]/).pop() ?? "";
}

/** Lowercased extension without the dot, or "" ("a.tar.gz" → "gz"). */
export function extensionOf(name) {
  const base = baseName(name);
  const dot = base.lastIndexOf(".");
  return dot > 0 && dot < base.length - 1 ? base.slice(dot + 1).toLowerCase() : "";
}

export function urlExtension(url) {
  try {
    return extensionOf(decodeURIComponent(new URL(url).pathname));
  } catch {
    return "";
  }
}

/**
 * Decides whether to take over a Chrome DownloadItem.
 * @returns {{take: boolean, reason: string}}
 */
export function decide(item, settings, ownExtensionId) {
  const no = (reason) => ({ take: false, reason });
  const yes = (reason) => ({ take: true, reason });

  if (!settings.enabled) return no("disabled");
  const url = item.finalUrl || item.url || "";
  // blob:, data: and file: URLs only exist inside the browser.
  if (!/^https?:\/\//i.test(url)) return no("not an http(s) URL");
  if (item.byExtensionId && item.byExtensionId === ownExtensionId) return no("started by IDM");
  if (item.state && item.state !== "in_progress") return no(`already ${item.state}`);

  const minBytes = (Number(settings.minSizeKB) || 0) * 1024;
  if (minBytes > 0 && item.totalBytes > 0 && item.totalBytes < minBytes) {
    return no("smaller than the minimum size");
  }

  const extensions = parseExtensions(settings.extensions);
  // The browser-determined filename is authoritative when present.
  const fileExt = extensionOf(item.filename);
  if (fileExt) return extensions.has(fileExt) ? yes(`.${fileExt}`) : no(`.${fileExt} is not in the list`);

  // URL extensions are only a hint: "/download.php" may well serve a zip.
  const urlExt = urlExtension(url);
  if (urlExt && extensions.has(urlExt)) return yes(`.${urlExt}`);

  const mime = String(item.mime ?? "").toLowerCase().split(";")[0].trim();
  if (TAKEOVER_MIME_PREFIXES.some((prefix) => mime.startsWith(prefix)) || TAKEOVER_MIMES.has(mime)) {
    return yes(mime);
  }
  return no(mime ? `${mime} is not a file type IDM takes` : "unknown file type");
}
