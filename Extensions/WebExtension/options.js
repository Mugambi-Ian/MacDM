import { createClient } from "./lib/api.js";
import { isToken, OPTION_KEYS, readOptions, validPort } from "./lib/options.js";
import { createPlatform } from "./platform.js";

const platform = createPlatform();
const { api } = platform;
const client = createClient({
  fetch: (...args) => globalThis.fetch(...args),
  setTimeout: (run, ms) => globalThis.setTimeout(run, ms),
  clearTimeout: (timer) => globalThis.clearTimeout(timer),
  browserName: () => platform.browserName(),
});
const byId = (id) => document.getElementById(id);
const SWITCHES = [
  "enabled", "interceptDownloads", "interceptClicks", "detectMedia", "detectForms", "sendCookies", "showPageNote",
];
// `tone` colours the dot in front: "good", "bad", or none while nothing is known.
const say = (text, tone = "") => {
  byId("result").textContent = text;
  byId("result").dataset.tone = tone;
};
const load = async () => readOptions(await api.storage.local.get(OPTION_KEYS), platform);

// What each option needs before it can work.
const NEEDS = {
  interceptClicks: { origins: ["<all_urls>"] },
  detectMedia: { origins: ["<all_urls>"] },
  detectForms: { origins: ["<all_urls>"] },
  sendCookies: { permissions: ["cookies"], origins: ["<all_urls>"] },
};

async function show() {
  const options = await load();
  // The stored token is never put back into the page.
  byId("token").value = "";
  byId("token").placeholder = options.token ? "Paired. Paste a new token to replace it." : "Not paired";
  byId("port").value = options.port;
  byId("bypassKey").value = options.bypassKey;
  byId("disabledSites").value = options.disabledSites.join("\n");
  for (const key of SWITCHES) byId(key).checked = options[key];
  byId("detectMedia-row").hidden = !platform.mediaDetection;
  for (const id of ["interceptDownloads-row", "detectForms-row", "detectForms-note"]) {
    byId(id).hidden = !platform.hasDownloads;
  }
}

// False when the field holds something that is not a token.
async function saveToken() {
  const token = byId("token").value.trim();
  if (!token) return true;
  if (!isToken(token)) {
    say("That is not a pairing token. Copy it from MacDM, Settings > Capture.", "bad");
    return false;
  }
  await api.storage.local.set({ token });
  await show();
  return true;
}

async function test() {
  if (!(await saveToken())) return;
  const options = await load();
  if (!options.token) return say("Paste the pairing token first.", "bad");
  say("Checking…");
  try {
    const { status, json } = await client.status(options);
    if (status === 200) say(`Connected to MacDM ${json?.version ?? ""}`, "good");
    else if (status === 401) say("MacDM did not accept this token.", "bad");
    else if (status === 429) say("Too many attempts. Wait a minute and try again.", "bad");
    else say(`MacDM answered with an error (${status}).`, "bad");
  } catch {
    say("MacDM is not running, or it uses another port.", "bad");
  }
}

async function toggle(key, checked) {
  const needs = NEEDS[key];
  // The request must come straight from the click, so nothing is awaited before it.
  if (needs && checked && !(await api.permissions.request(needs))) {
    byId(key).checked = false;
    return say("The permission was not granted.", "bad");
  }
  await api.storage.local.set({ [key]: checked });
  if (needs && !checked) await release();
}

// Gives back the permissions that no option needs any more.
async function release() {
  const options = await load();
  const gone = { permissions: [], origins: [] };
  if (!options.sendCookies) gone.permissions.push("cookies");
  if (![options.sendCookies, options.interceptClicks, options.detectMedia, options.detectForms].includes(true)) gone.origins.push("<all_urls>");
  try {
    await api.permissions.remove(gone);
  } catch {
    // Some browsers manage these themselves.
  }
}

byId("paste").addEventListener("click", async () => {
  try {
    byId("token").value = (await navigator.clipboard.readText()).trim();
    // The app then lists this browser as connected.
    await test();
  } catch {
    byId("token").focus();
    say("Press Command-V to paste into the field.");
  }
});
byId("test").addEventListener("click", test);
byId("token").addEventListener("change", async () => {
  if (byId("token").value.trim()) await test();
});
byId("port").addEventListener("change", async (event) => {
  await api.storage.local.set({ port: validPort(event.target.value) });
  await show();
});
byId("bypassKey").addEventListener("change", (event) =>
  api.storage.local.set({ bypassKey: event.target.value }));
byId("disabledSites").addEventListener("change", async (event) => {
  const { disabledSites } = readOptions({ disabledSites: event.target.value.split("\n") }, platform);
  await api.storage.local.set({ disabledSites });
  await show();
});
for (const key of SWITCHES) {
  byId(key).addEventListener("change", (event) => toggle(key, event.target.checked));
}

show().finally(() => {
  // From here on a switch slides when it is turned. Reading the width applies the styles first.
  void document.body.offsetWidth;
  document.body.classList.remove("loading");
});
