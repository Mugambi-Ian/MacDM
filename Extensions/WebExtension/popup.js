import { isFresh, relativeTime, showLink, STATUS } from "./lib/recent.js";
import { createPlatform } from "./platform.js";

const { api } = createPlatform();
const M_TYPES = { video: "Video", hls: "HLS", dash: "DASH" };
const CONNECTION = {
  connected: "Connected",
  stopped: "MacDM is not running",
  unpaired: "Not paired",
};
const byId = (id) => document.getElementById(id);
let tab;

const send = (message) => api.runtime.sendMessage(message).catch(() => undefined);
// The browser asks before it opens the app, as for any link of another application.
const openApp = (id) => api.tabs.update({ url: showLink(id) });

// Page and app strings are only ever set as text, never as markup.
function element(tag, text, className) {
  const node = document.createElement(tag);
  if (text !== undefined) node.textContent = text;
  if (className) node.className = className;
  return node;
}

const setText = (node, text) => {
  if (node.textContent !== text) node.textContent = text;
};

function fileName(url) {
  const last = url.pathname.split("/").pop();
  try {
    return decodeURIComponent(last);
  } catch {
    return last;
  }
}

// A name that is too long is cut on screen and whole in the tooltip.
function downloadRow(title, note, message) {
  const row = element("li", undefined, "row");
  const text = element("span", undefined, "text");
  const name = element("span", title, "title");
  name.title = title;
  text.append(name, element("span", note, "note"));
  const button = element("button", "Download", "button small tinted");
  button.type = "button";
  button.addEventListener("click", async () => {
    button.disabled = true;
    const result = await send(message);
    button.textContent = result?.ok ? "Sent" : "Failed";
    button.dataset.result = result?.ok ? "sent" : "failed";
    // It was sent from here, under the owner's eyes.
    await send({ type: "seen" });
    await refresh();
  });
  row.append(text, button);
  return row;
}

// From here on a switch slides when it is turned. Reading the width applies the styles first.
function settle() {
  void document.body.offsetWidth;
  document.body.classList.remove("loading");
}

function fill(name, rows) {
  byId(name).replaceChildren(...rows);
  byId(`${name}-section`).hidden = rows.length === 0;
}

// One of the latest downloads this browser sent. A click shows it in MacDM.
function recentRow(entry) {
  const item = element("li");
  const button = element("button", undefined, "row");
  button.type = "button";
  button.title = `Show “${entry.name}” in MacDM`;
  button.addEventListener("click", () => openApp(entry.id));
  const mark = element("span", undefined, "mark");
  mark.setAttribute("aria-hidden", "true");
  const line = element("span", undefined, "line");
  const time = element("span", undefined, "time");
  line.append(element("span", entry.name, "title"), time);
  const note = element("span", undefined, "note");
  const bar = element("progress");
  bar.max = 1;
  bar.setAttribute("aria-label", `Progress of ${entry.name}`);
  const text = element("span", undefined, "text");
  text.append(line, note, bar);
  button.append(mark, text);
  item.append(button);
  return {
    key: `${entry.at} ${entry.name}`,
    item,
    update(current, now) {
      const fresh = isFresh(current, now);
      const known = typeof current.fraction === "number";
      item.classList.toggle("fresh", fresh);
      item.dataset.outcome = current.outcome;
      // For its first seconds a row says what became of the hand-off, then what the download does.
      mark.dataset.state = current.activity && !fresh ? "active" : current.outcome;
      setText(time, relativeTime(current.at, now));
      setText(note, [
        current.activity ?? STATUS[current.outcome],
        known ? `${Math.round(current.fraction * 100)}%` : "",
      ].filter(Boolean).join(" · "));
      bar.hidden = !current.activity;
      if (known) bar.value = current.fraction;
      else bar.removeAttribute("value");
    },
  };
}

let shownMedia = "";
let shownRecent = [];

// Rebuilding would take the pointer and the keyboard off a row, so only when the list changed.
function showRecent(entries, sent) {
  const same = entries.length === shownRecent.length
    && entries.every((entry, index) => shownRecent[index].key === `${entry.at} ${entry.name}`);
  if (!same) {
    shownRecent = entries.map(recentRow);
    fill("downloads", shownRecent.map((row) => row.item));
  }
  const now = Date.now();
  entries.forEach((entry, index) => shownRecent[index].update(entry, now));
  // The number counts what went to MacDM since the browser was opened; the rows are the latest.
  setText(byId("downloads-title"), sent ? `Downloads · ${sent}` : "Downloads");
}

async function refresh() {
  const state = await send({ type: "popupState", tabId: tab?.id, pageURL: tab?.url });
  if (!state) return;
  setText(byId("connection"), CONNECTION[state.connection]);
  byId("connection").dataset.state = state.connection;
  byId("pair-card").hidden = state.connection !== "unpaired";
  byId("enabled").checked = state.enabled;
  byId("site-row").hidden = !state.host;
  setText(byId("site-host"), state.host);
  byId("site-disabled").checked = state.siteDisabled;
  showRecent(state.downloads ?? [], state.sent);
  // Rebuilding would reset the buttons, so only when the list changed.
  const media = JSON.stringify(state.media);
  if (media !== shownMedia) {
    shownMedia = media;
    fill("media", state.media.map((item) => {
      const url = new URL(item.url);
      return downloadRow(fileName(url) || M_TYPES[item.kind], `${M_TYPES[item.kind]} · ${url.hostname}`, {
        type: "downloadMedia", url: item.url, tabId: tab.id, pageURL: tab.url, incognito: tab.incognito,
      });
    }));
  }
  return state;
}

async function start() {
  [tab] = await api.tabs.query({ active: true, currentWindow: true });
  byId("enabled").addEventListener("change", async (event) => {
    await send({ type: "setEnabled", enabled: event.target.checked });
  });
  byId("site-disabled").addEventListener("change", async (event) => {
    const state = await send({ type: "popupState", tabId: tab?.id, pageURL: tab?.url });
    await send({ type: "setSiteDisabled", host: state?.host, disabled: event.target.checked });
    await refresh();
  });
  byId("open-app").addEventListener("click", () => openApp());
  byId("view-all").addEventListener("click", () => openApp());
  byId("open-options").addEventListener("click", () => api.runtime.openOptionsPage());
  byId("pair").addEventListener("click", () => api.runtime.openOptionsPage());
  // Opening the popup is looking at what was sent: the count leaves the badge.
  await send({ type: "seen" });
  const state = await refresh();
  settle();
  if (state?.showLinks && state.connection === "connected") {
    const result = await send({ type: "pageLinks", tabId: tab?.id });
    fill("links", (result?.links ?? []).slice(0, 20).map((link) => {
      const url = new URL(link);
      return downloadRow(fileName(url) || url.hostname, url.hostname, {
        type: "downloadLink", url: link, tabId: tab.id, pageURL: tab.url, incognito: tab.incognito,
      });
    }));
  }
  // The app allows 60 requests a minute.
  setInterval(refresh, 3000);
}

start();
