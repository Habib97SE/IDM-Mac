import { DEFAULT_SETTINGS } from "./rules.js";

const HOST = "com.idm.bridge";
const $ = (id) => document.getElementById(id);

async function load() {
  const settings = await chrome.storage.sync.get({ ...DEFAULT_SETTINGS });
  $("enabled").checked = settings.enabled;
  $("extensions").value = settings.extensions;
  $("minSize").value = settings.minSizeKB;

  const { activity = [] } = await chrome.storage.local.get("activity");
  const list = $("activity");
  list.replaceChildren(
    ...(activity.length ? activity : [{ kind: "", detail: "Nothing yet" }]).map(({ kind, detail, at }) => {
      const li = document.createElement("li");
      const time = at ? new Date(at).toLocaleTimeString() + " " : "";
      li.textContent = `${time}${kind ? kind + ": " : ""}${detail ?? ""}`;
      li.title = li.textContent;
      return li;
    }),
  );
}

async function checkConnection() {
  const status = $("status");
  status.className = "";
  status.textContent = "Checking connection…";
  try {
    const reply = await chrome.runtime.sendNativeMessage(HOST, { type: "ping" });
    if (reply?.accepted) {
      status.textContent = "● Connected to IDM";
      status.className = "ok";
    } else {
      // The app is started automatically for the first download.
      status.textContent = "IDM isn't running (it starts on the next download)";
    }
  } catch (error) {
    status.textContent = "Bridge not installed: run Scripts/install-browser-bridge.sh";
    status.className = "bad";
    status.title = error?.message || String(error);
  }
}

$("enabled").addEventListener("change", (event) => chrome.storage.sync.set({ enabled: event.target.checked }));
$("extensions").addEventListener("change", (event) => chrome.storage.sync.set({ extensions: event.target.value }));
$("minSize").addEventListener("change", (event) =>
  chrome.storage.sync.set({ minSizeKB: Math.max(0, Number(event.target.value) || 0) }),
);
$("recheck").addEventListener("click", checkConnection);

load();
checkConnection();
