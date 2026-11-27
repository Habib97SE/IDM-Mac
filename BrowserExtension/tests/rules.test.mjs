// node --test BrowserExtension/tests
import assert from "node:assert/strict";
import { test } from "node:test";
import { DEFAULT_SETTINGS, decide, extensionOf, parseExtensions, urlExtension } from "../chrome/rules.js";

const settings = { ...DEFAULT_SETTINGS };
const item = (fields) => ({ id: 1, state: "in_progress", url: "https://example.com/", filename: "", mime: "", totalBytes: -1, ...fields });

test("takes over listed extensions from the browser's filename", () => {
  assert.equal(decide(item({ filename: "/Users/me/Downloads/setup.dmg" }), settings).take, true);
});

test("browser filename wins over the URL", () => {
  const result = decide(item({ url: "https://e.com/file.zip", filename: "/x/page.html" }), settings);
  assert.equal(result.take, false);
});

test("URL extension is used when the filename isn't known yet", () => {
  assert.equal(decide(item({ url: "https://e.com/releases/v1/app.tar.gz?token=abc" }), settings).take, true);
});

test("dynamic URLs fall back to the MIME type", () => {
  assert.equal(decide(item({ url: "https://e.com/download.php?id=7", mime: "application/zip" }), settings).take, true);
  assert.equal(decide(item({ url: "https://e.com/watch?v=1", mime: "video/mp4" }), settings).take, true);
  assert.equal(decide(item({ url: "https://e.com/get", mime: "application/octet-stream; charset=binary" }), settings).take, true);
  assert.equal(decide(item({ url: "https://e.com/download.php", mime: "text/html" }), settings).take, false);
});

test("uses finalUrl (after redirects) when present", () => {
  const result = decide(item({ url: "https://e.com/r", finalUrl: "https://cdn.e.com/big.iso" }), settings);
  assert.equal(result.take, true);
});

test("never takes blob:, data: or file: URLs", () => {
  for (const url of ["blob:https://e.com/1234", "data:application/zip;base64,AA==", "file:///tmp/a.zip"]) {
    assert.equal(decide(item({ url, filename: "/x/a.zip" }), settings).take, false, url);
  }
});

test("respects the enable switch and the minimum size", () => {
  assert.equal(decide(item({ filename: "/x/a.zip" }), { ...settings, enabled: false }).take, false);
  const small = item({ filename: "/x/a.zip", totalBytes: 10 * 1024 });
  assert.equal(decide(small, { ...settings, minSizeKB: 100 }).take, false);
  assert.equal(decide({ ...small, totalBytes: -1 }, { ...settings, minSizeKB: 100 }).take, true, "unknown size isn't 'small'");
});

test("ignores downloads that are not in progress or started by IDM itself", () => {
  assert.equal(decide(item({ filename: "/x/a.zip", state: "complete" }), settings).take, false);
  assert.equal(decide(item({ filename: "/x/a.zip", byExtensionId: "me" }), settings, "me").take, false);
});

test("helpers", () => {
  assert.deepEqual([...parseExtensions(" ZIP, .rar *.7z\nmp4 ")], ["zip", "rar", "7z", "mp4"]);
  assert.equal(extensionOf("C:\\dl\\Movie.MKV"), "mkv");
  assert.equal(extensionOf(".bashrc"), "");
  assert.equal(extensionOf("noext"), "");
  assert.equal(urlExtension("https://e.com/a%20b.pdf#x"), "pdf");
  assert.equal(urlExtension("not a url"), "");
});
