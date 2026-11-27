// Watches every download Chrome starts (link clicks, redirects, scripts,
// "Save link as") and hands matching ones to the IDM app through the native
// messaging host. If IDM declines or can't be reached, Chrome's own download
// simply continues.

import { DEFAULT_SETTINGS, baseName, decide } from "./rules.js";

const HOST = "com.idm.bridge";
const MAX_ACTIVITY = 8;

async function getSettings() {
  return chrome.storage.sync.get({ ...DEFAULT_SETTINGS });
}

/** Records a line for the popup's "Recent activity" list. */
async function logActivity(kind, detail) {
  const { activity = [] } = await chrome.storage.local.get("activity");
  activity.unshift({ kind, detail, at: Date.now() });
  await chrome.storage.local.set({ activity: activity.slice(0, MAX_ACTIVITY) });
}

/** The Cookie header Chrome would send for `url`, including HttpOnly cookies. */
async function cookieHeader(url) {
  try {
    const cookies = await chrome.cookies.getAll({ url });
    return cookies.map((cookie) => `${cookie.name}=${cookie.value}`).join("; ");
  } catch {
    return "";
  }
}

async function handOff(url, { referrer = "", fileName = "", mime = "", totalBytes = -1 } = {}) {
  return chrome.runtime.sendNativeMessage(HOST, {
    type: "download",
    url,
    referrer,
    userAgent: navigator.userAgent,
    cookies: await cookieHeader(url),
    fileName,
    mime,
    totalBytes,
  });
}

chrome.downloads.onCreated.addListener(async (item) => {
  const decision = decide(item, await getSettings(), chrome.runtime.id);
  if (!decision.take) return;

  const url = item.finalUrl || item.url;
  // Hold Chrome's download while asking IDM, so nothing is lost if IDM declines.
  await chrome.downloads.pause(item.id).catch(() => {});
  try {
    const reply = await handOff(url, {
      referrer: item.referrer,
      fileName: baseName(item.filename),
      mime: item.mime,
      totalBytes: item.totalBytes,
    });
    if (reply?.accepted) {
      await chrome.downloads.cancel(item.id).catch(() => {});
      await chrome.downloads.erase({ id: item.id }).catch(() => {});
      await logActivity("sent", url);
      return;
    }
    await logActivity("declined", reply?.error || "IDM declined the download");
  } catch (error) {
    await logActivity("error", error?.message || String(error));
  }
  await chrome.downloads.resume(item.id).catch(() => {});
});

chrome.runtime.onInstalled.addListener(() => {
  chrome.contextMenus.create({
    id: "idm-download",
    title: "Download with IDM",
    contexts: ["link", "video", "audio", "image"],
  });
});

chrome.contextMenus.onClicked.addListener(async (info, tab) => {
  const url = info.linkUrl || info.srcUrl;
  if (!url || !/^https?:\/\//i.test(url)) {
    await logActivity("error", "Only http(s) links can be sent to IDM");
    return;
  }
  try {
    const reply = await handOff(url, { referrer: info.pageUrl || tab?.url || "" });
    await logActivity(reply?.accepted ? "sent" : "declined", reply?.accepted ? url : reply?.error);
  } catch (error) {
    await logActivity("error", error?.message || String(error));
  }
});
