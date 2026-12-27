import { createPlatform } from "./platform.js";

const { api } = createPlatform();
const M_TYPES = { video: "Video", hls: "HLS", dash: "DASH" };
const CONNECTION = {
  connected: "Connected",
  stopped: "MacDM is not running",
  unpaired: "Not paired — open Options",
};
const byId = (id) => document.getElementById(id);
let tab;

const send = (message) => api.runtime.sendMessage(message).catch(() => undefined);

// Page and app strings are only ever set as text, never as markup.
function element(tag, text, className) {
  const node = document.createElement(tag);
  if (text !== undefined) node.textContent = text;
  if (className) node.className = className;
  return node;
}

function downloadRow(label, message) {
  const row = element("li");
  const button = element("button", "Download");
  button.type = "button";
  button.addEventListener("click", async () => {
    button.disabled = true;
    const result = await send(message);
    button.textContent = result?.ok ? "Sent" : "Failed";
  });
  row.append(element("span", label, "grow"), button);
  return row;
}

function fill(name, rows) {
  byId(name).replaceChildren(...rows);
  byId(`${name}-section`).hidden = rows.length === 0;
}

const fileLabel = (url) => {
  const { hostname, pathname } = new URL(url);
  return `${hostname} · ${pathname.split("/").pop() || "/"}`;
};

let shownMedia = "";

async function refresh() {
  const state = await send({ type: "popupState", tabId: tab?.id, pageURL: tab?.url });
  if (!state) return;
  byId("connection").textContent = CONNECTION[state.connection];
  byId("enabled").checked = state.enabled;
  byId("site-row").hidden = !state.host;
  byId("site-disabled").checked = state.siteDisabled;
  // Rebuilding would reset the buttons, so only when the list changed.
  const media = JSON.stringify(state.media);
  if (media !== shownMedia) {
    shownMedia = media;
    fill("media", state.media.map((item) => {
      const url = new URL(item.url);
      return downloadRow(`${url.hostname} · ${M_TYPES[item.kind]}`, {
        type: "downloadMedia", url: item.url, tabId: tab.id, pageURL: tab.url, incognito: tab.incognito,
      });
    }));
  }
  fill("jobs", state.jobs.map((job) => {
    const row = element("li");
    const bar = element("progress");
    bar.max = 1;
    if (typeof job.fraction === "number") bar.value = job.fraction;
    bar.setAttribute("aria-label", `Progress of ${job.name}`);
    row.append(element("span", String(job.name ?? ""), "grow"), bar);
    return row;
  }));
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
  byId("open-app").addEventListener("click", () => api.tabs.update({ url: "macdm://show" }));
  byId("open-options").addEventListener("click", () => api.runtime.openOptionsPage());
  const state = await refresh();
  if (state?.showLinks && state.connection === "connected") {
    const result = await send({ type: "pageLinks", tabId: tab?.id });
    fill("links", (result?.links ?? []).slice(0, 20).map((url) =>
      downloadRow(fileLabel(url), {
        type: "downloadLink", url, tabId: tab.id, pageURL: tab.url, incognito: tab.incognito,
      })));
  }
  // The app allows 60 requests a minute.
  setInterval(refresh, 3000);
}

start();
