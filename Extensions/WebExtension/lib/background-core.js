// The service worker's logic. Everything it touches is passed in, so tests can mock it.
import "./match.js";
import "./toast.js";
import { createClient, readCaptureSettings, TIMEOUTS } from "./api.js";
import { decideLocal, decideWithSettings, downloadName, knownSize } from "./decide.js";
import { addMedia, classifyResponse, jobKind, visibleMedia } from "./media.js";
import { OPTION_KEYS, readOptions } from "./options.js";
import {
  addEntry, badgeCount, entryFor, jobIdOf, noteFor, outcomeOf, readCounts, readRecent, withProgress,
} from "./recent.js";
import { buildJob, buildRequest, joinCookies, kindForURL, selectionURLs } from "./request.js";

const M = globalThis.MacDMMatch;
const showNote = globalThis.MacDMNote;
export const PING_FRESH = 5000;
export const SETTINGS_FRESH = 60000;
export const BADGE_TIME = 4000;
// White text is readable on each of them.
export const BADGE_COLORS = { sent: "#1a7f37", failed: "#d70015", media: "#6e6e73", text: "#ffffff" };
const BYPASS_FRESH = 5000;
const BYPASS_SAME_URL = 30000;
// How long after a form was sent its download may begin.
const FORM_FRESH = 600000;
const FORMS_KEPT = 50;
const SCRIPT_ID = "macdm-content";
const SCRIPT_FILES = ["lib/match.js", "lib/toast.js", "content.js"];

export const MENUS = [
  { id: "link", title: "Download Link with MacDM", contexts: ["link"] },
  { id: "media", title: "Download with MacDM", contexts: ["image", "video", "audio"] },
  { id: "selection", title: "Download Selected Links with MacDM", contexts: ["selection"] },
  { id: "page", title: "Download All Links with MacDM…", contexts: ["page"] },
];

// Run in the page by chrome.scripting; they must not use anything from this file.
function pageLinks() {
  return Array.from(document.querySelectorAll("a[href]"), (a) => String(a.href));
}

function selectedLinks() {
  const selection = window.getSelection();
  if (!selection || selection.isCollapsed) return [];
  return Array.from(document.querySelectorAll("a[href]"))
    .filter((a) => selection.containsNode(a, true))
    .map((a) => String(a.href));
}

export function createBackground({ platform, fetch, now, setTimeout, clearTimeout, randomUUID }) {
  const api = platform.api;
  const client = createClient({ fetch, setTimeout, clearTimeout, browserName: () => platform.browserName() });
  let pingAt = null;
  let settingsCache = null;
  let bypasses = [];
  let optionHeldAt = null;
  let media = null;
  let forms = null;
  let recent = null;
  let counts = null;
  let passing = null;
  let badgeRun = 0;

  const loadOptions = async () => readOptions(await api.storage.local.get(OPTION_KEYS), platform);

  async function isRunning(options) {
    if (pingAt !== null && now() - pingAt < PING_FRESH) return true;
    let ok = false;
    try {
      ok = await client.ping(options);
    } catch {
      ok = false;
    }
    pingAt = ok ? now() : null;
    return ok;
  }

  // Cached for 60 s. An older copy is used when the app does not answer; the ping still guards.
  async function captureSettings(options, timeout = TIMEOUTS.ping) {
    if (settingsCache && now() - settingsCache.at < SETTINGS_FRESH) return settingsCache.value;
    try {
      const { status, json } = await client.captureSettings(options, timeout);
      if (status === 401) return (settingsCache = null);
      const value = status === 200 ? readCaptureSettings(json) : null;
      if (value) settingsCache = { at: now(), value };
    } catch {
      // Unreachable.
    }
    return settingsCache?.value ?? null;
  }

  // Cookies are read only when the owner turned it on, and only for the download's own URL.
  async function cookiesFor(url, options) {
    if (!options.sendCookies || !api.cookies || !M.isWebURL(url)) return undefined;
    try {
      return joinCookies(await api.cookies.getAll({ url })) || undefined;
    } catch {
      return undefined;
    }
  }

  // Badge. It says, in this order: a sign that passes after 4 s ("!" after a failure), how many
  // downloads went to MacDM that the owner has not looked at yet, and the tab's media.

  async function activeTab() {
    try {
      const [tab] = await api.tabs.query({ active: true, lastFocusedWindow: true });
      return tab;
    } catch {
      return undefined;
    }
  }

  async function paint(details, text, color) {
    try {
      await api.action.setBadgeBackgroundColor?.({ ...details, color });
      await api.action.setBadgeTextColor?.({ ...details, color: BADGE_COLORS.text });
    } catch {
      // Colours are decoration: the text still shows.
    }
    await api.action.setBadgeText({ ...details, text });
  }

  async function generalBadge() {
    return passing ?? { text: badgeCount((await loadCounts()).unseen), color: BADGE_COLORS.sent };
  }

  // A tab has a badge of its own only while it has media: its count hides behind anything else.
  async function tabBadge(tabId) {
    if (tabId === undefined) return;
    const count = visibleMedia((await loadMedia())[tabId] ?? []).length;
    if (!count) return;
    const general = await generalBadge();
    if (general.text) await paint({ tabId }, general.text, general.color);
    else await paint({ tabId }, String(count), BADGE_COLORS.media);
  }

  async function showBadge() {
    const general = await generalBadge();
    await paint({}, general.text, general.color);
    for (const tabId of Object.keys(await loadMedia())) {
      try {
        await tabBadge(Number(tabId));
      } catch {
        // The tab has closed.
      }
    }
  }

  async function flash(text) {
    const run = ++badgeRun;
    passing = { text, color: text === "!" ? BADGE_COLORS.failed : BADGE_COLORS.sent };
    setTimeout(async () => {
      if (run !== badgeRun) return;
      passing = null;
      await showBadge().catch(() => {});
    }, BADGE_TIME);
    await showBadge();
  }

  // What the owner is told (spec/07 section 4.9). The five latest downloads stay with the profile;
  // the counts last as long as the browser is open.

  function loadRecent() {
    recent ??= (async () => readRecent((await api.storage.local.get("recent")).recent))().catch(() => []);
    return recent;
  }

  function loadCounts() {
    counts ??= (async () => readCounts((await api.storage.session?.get("counts"))?.counts))()
      .catch(() => readCounts());
    return counts;
  }

  async function saveCounts(value) {
    counts = Promise.resolve(value);
    await api.storage.session?.set({ counts: value });
  }

  // One change at a time: several downloads may arrive together, and each adds to what the one
  // before it wrote.
  let keeping = Promise.resolve();
  function inTurn(run) {
    const done = keeping.then(run);
    keeping = done.catch(() => {});
    return done;
  }

  const remember = (entry, accepted) => inTurn(async () => {
    const list = addEntry(await loadRecent(), entry);
    recent = Promise.resolve(list);
    await api.storage.local.set({ recent: list });
    if (!accepted) return;
    const { sent, unseen } = await loadCounts();
    await saveCounts({ sent: sent + accepted, unseen: unseen + accepted });
  });

  async function seen() {
    await inTurn(async () => {
      const { sent, unseen } = await loadCounts();
      if (unseen) await saveCounts({ sent, unseen: 0 });
    });
    await showBadge();
  }

  // The page says it too, where the extension may touch it.
  async function showOnPage(tabId, entry) {
    const note = noteFor(entry);
    if (!note || tabId === undefined || !(await loadOptions()).showPageNote) return;
    try {
      if ((await api.tabs.sendMessage(tabId, { type: "note", note }, { frameId: 0 })) === true) return;
    } catch {
      // No content script in that tab.
    }
    try {
      await api.scripting.executeScript({ target: { tabId }, func: showNote, args: [note] });
    } catch {
      // No access to that page: the badge and the popup still say it.
    }
  }

  // Tells the owner what became of a request. Nothing from a private window is kept or counted:
  // there the badge shows a sign for a moment, and the page its note.
  async function report(inputs, result, { tabId, incognito = false, onPage = true } = {}) {
    const entry = inputs.length ? entryFor(inputs, result, now()) : null;
    const went = result.ok && !result.omitted;
    try {
      if (entry && !incognito) await remember(entry, result.accepted);
      if (!went) await flash("!");
      else if (incognito) await flash("✓");
      else await showBadge();
    } catch {
      // Feedback only.
    }
    if (entry && onPage) showOnPage(tabId, entry).catch(() => {});
  }

  // Sending.

  // `taken`: MacDM is downloading the file, so nobody else has to. `ok`: it has at least been dealt
  // with, which includes MacDM asking the owner. With `recall` the browser still has a copy of its
  // own: when no answer comes in time the request is taken back, so that only one of the two goes on.
  async function post(options, jobs, { confirm = false, recall = false } = {}) {
    const failed = { ok: false, taken: false, omitted: 0, accepted: 0 };
    if (!jobs.length) return failed;
    const request = recall ? randomUUID() : undefined;
    const { body, omitted } = buildRequest(jobs, { confirm, browser: platform.browserName(), request });
    try {
      const { status, json } = await client.addJobs(options, body);
      if (status !== 201) return { ...failed, omitted };
      const count = (list) => (Array.isArray(list) ? list.length : 0);
      // A duplicate is already on its way here. A file finished earlier is not: the app asks, and
      // until the owner answers the browser's copy is the only one.
      const taken = count(json?.ids) + count(json?.duplicates) > 0;
      const ok = taken || body.confirm || count(json?.completed) > 0;
      return {
        ok,
        taken,
        omitted: omitted + count(json?.rejected),
        accepted: ok ? body.jobs.length - count(json?.rejected) : 0,
        id: jobIdOf(body.jobs.length, json),
      };
    } catch {
      pingAt = null;
      const kept = recall && (await keptAfterAll(options, request));
      return { ok: kept, taken: kept, omitted, accepted: kept ? body.jobs.length : 0 };
    }
  }

  // True when MacDM had begun after all and keeps the download.
  async function keptAfterAll(options, request) {
    try {
      const { status, json } = await client.withdraw(options, request);
      return status === 200 && json?.kept === true;
    } catch {
      return false;
    }
  }

  // Context menu, popup and click hand-offs: explicit requests for particular URLs.
  // From a private window no cookies are sent: those read here are the normal profile's.
  async function send(inputs, { confirm = false, recall = false, tabId, incognito = false } = {}) {
    const options = await loadOptions();
    let result = { ok: false, taken: false, omitted: 0, accepted: 0 };
    if (options.token && inputs.length) {
      const jobs = [];
      for (const input of inputs.slice(0, 200)) {
        const cookies = incognito ? undefined : await cookiesFor(input.url, options);
        const job = buildJob({ ...input, cookies, userAgent: platform.userAgent });
        if (job) jobs.push(job);
      }
      result = await post(options, jobs, { confirm, recall });
      result.omitted += Math.max(0, inputs.length - 200);
    }
    await report(inputs, result, { tabId, incognito });
    const { ok, taken, omitted } = result;
    return { ok, taken, omitted };
  }

  // Chromium download take-over.

  function takeBypass(item) {
    const time = now();
    bypasses = bypasses.filter((b) => time - b.at < BYPASS_SAME_URL);
    const index = bypasses.findIndex(
      (b) => time - b.at < BYPASS_FRESH || b.url === item.url || b.url === item.finalUrl,
    );
    if (index < 0) return false;
    bypasses.splice(index, 1);
    return true;
  }

  // Requests with a body, by address. Kept for the session: the browser may stop this worker while
  // the server is still preparing the file.
  function loadForms() {
    forms ??= (async () => (await api.storage.session?.get("forms"))?.forms ?? [])().catch(() => []);
    return forms;
  }

  // The browser reports requests only for sites the extension has access to.
  async function onRequest(details) {
    if (details.method === "GET" || details.method === "HEAD" || !M.isWebURL(details.url)) return;
    const time = now();
    const list = await loadForms();
    list.push({ url: details.url, at: time });
    const kept = list.filter((form) => time - form.at < FORM_FRESH).slice(-FORMS_KEPT);
    list.splice(0, list.length, ...kept);
    await api.storage.session?.set({ forms: list });
  }

  async function cameFromForm(item) {
    const time = now();
    return (await loadForms()).some(
      (form) => time - form.at < FORM_FRESH && (form.url === item.url || form.url === item.finalUrl),
    );
  }

  // Resolves with what the send returned once MacDM has the download, else with null: any "no" or
  // failure leaves it to the browser.
  async function takeOver(item) {
    const bypassed = takeBypass(item);
    const options = await loadOptions();
    if (!decideLocal(item, options, bypassed).take) return null;
    // MacDM could only ask for the address again, without what the form sent.
    if (await cameFromForm(item)) return null;
    const settings = await captureSettings(options);
    if (!settings || !decideWithSettings(item, options, settings).take) return null;
    if (!(await isRunning(options))) return null;
    // An incognito download must not receive the normal profile's cookies.
    const cookies = item.incognito ? undefined : await cookiesFor(item.url, options);
    const job = buildJob({
      url: item.url,
      finalUrl: item.finalUrl,
      filename: downloadName(item),
      referrer: item.referrer,
      mime: item.mime,
      size: knownSize(item),
      userAgent: platform.userAgent,
      cookies,
    });
    // Without its cookies the download could fail in MacDM, so the browser keeps it.
    if (!job || (cookies && !job.cookies)) return null;
    const result = await post(options, [job], { recall: true });
    return result.taken ? result : null;
  }

  async function onDeterminingFilename(item, suggest) {
    let taken = null;
    try {
      taken = await takeOver(item);
      if (taken) {
        await api.downloads.cancel(item.id);
        await api.downloads.erase({ id: item.id });
      }
    } catch {
      // The browser keeps the download.
    } finally {
      try {
        suggest();
      } catch {
        // The download is already gone.
      }
    }
    if (!taken) return;
    // The download names no tab. The note goes to the one in front, unless one of the two is private.
    const tab = await activeTab();
    const incognito = Boolean(item.incognito);
    await report([{ url: item.url, filename: downloadName(item) }], taken, {
      tabId: tab?.id, incognito, onPage: Boolean(tab?.incognito) === incognito,
    });
  }

  // Context menus.

  async function createMenus() {
    await api.contextMenus.removeAll();
    for (const menu of MENUS) api.contextMenus.create(menu);
  }

  async function runInTab(tab, frameId, func) {
    const target = { tabId: tab.id };
    if (frameId) target.frameIds = [frameId];
    const results = await api.scripting.executeScript({ target, func });
    return results?.[0]?.result ?? [];
  }

  // Links on the page whose type MacDM captures; null when MacDM cannot be asked.
  async function downloadableLinks(tab, frameId) {
    const options = await loadOptions();
    const settings = options.token ? await captureSettings(options, TIMEOUTS.read) : null;
    if (!settings) return null;
    const links = await runInTab(tab, frameId, pageLinks);
    return [...new Set(links)].filter(
      (url) => M.isWebURL(url) && M.matchesCapture(M.fileNameFromURL(url), settings.captureExtensions),
    );
  }

  async function onMenu(info, tab) {
    const referrer = info.frameUrl || info.pageUrl || tab?.url;
    const held = info.modifiers?.includes("Alt") || (optionHeldAt !== null && now() - optionHeldAt < 30000);
    optionHeldAt = null;
    const common = { tabId: tab?.id, incognito: tab?.incognito };
    try {
      if (info.menuItemId === "link" || info.menuItemId === "media") {
        const url = info.menuItemId === "link" ? info.linkUrl : info.srcUrl;
        const kind = kindForURL(url);
        // Only links may be magnet links.
        const inputs = kind === "http" || (kind === "torrent" && info.menuItemId === "link")
          ? [{ url, referrer, kind }]
          : [];
        return await send(inputs, { ...common, confirm: held });
      }
      let urls;
      if (info.menuItemId === "selection") {
        let hrefs = [];
        try {
          hrefs = await runInTab(tab, info.frameId, selectedLinks);
        } catch {
          // The page does not allow scripts; the selected text still counts.
        }
        urls = selectionURLs(info.selectionText, hrefs);
      } else if (info.menuItemId === "page") {
        urls = (await downloadableLinks(tab, info.frameId)) ?? [];
      } else {
        return;
      }
      return await send(urls.map((url) => ({ url, referrer })), { ...common, confirm: true });
    } catch {
      await flash("!").catch(() => {});
    }
  }

  // Media.

  function loadMedia() {
    media ??= (async () => (await api.storage.session?.get("media"))?.media ?? {})().catch(() => ({}));
    return media;
  }

  async function saveMedia() {
    await api.storage.session?.set({ media: await loadMedia() });
  }

  async function record(tabId, items) {
    const all = await loadMedia();
    let list = all[tabId] ?? [];
    const before = list;
    for (const item of items) list = addMedia(list, item);
    if (list === before) return;
    all[tabId] = list;
    await saveMedia();
    await tabBadge(tabId);
  }

  async function forget(tabId) {
    const all = await loadMedia();
    if (!all[tabId]) return;
    delete all[tabId];
    await saveMedia();
    // Without a text of its own the tab shows the general badge again.
    try {
      await api.action.setBadgeText({ tabId, text: null });
    } catch {
      await api.action.setBadgeText({ tabId, text: "" }).catch(() => {});
    }
  }

  async function onHeaders(details) {
    if (details.tabId < 0) return;
    const kind = classifyResponse(details.url, details.responseHeaders);
    if (!kind || !(await loadOptions()).detectMedia) return;
    await record(details.tabId, [{ url: details.url, kind }]);
  }

  // Content script.

  const needsContentScript = (options) =>
    options.interceptClicks || (!platform.hasDownloads && options.detectMedia);

  let syncing = Promise.resolve();
  function syncContentScript() {
    syncing = syncing.then(async () => {
      const options = await loadOptions();
      const granted = await api.permissions.contains({ origins: ["<all_urls>"] });
      const registered = await api.scripting.getRegisteredContentScripts({ ids: [SCRIPT_ID] });
      const wanted = granted && needsContentScript(options);
      // A registration from an earlier version names other files.
      const files = registered[0]?.js;
      const stale = Array.isArray(files) && files.join() !== SCRIPT_FILES.join();
      if (registered.length && (!wanted || stale)) {
        await api.scripting.unregisterContentScripts({ ids: [SCRIPT_ID] });
      }
      if (wanted && (!registered.length || stale)) {
        await api.scripting.registerContentScripts([{
          id: SCRIPT_ID,
          matches: ["<all_urls>"],
          js: SCRIPT_FILES,
          runAt: "document_start",
          allFrames: true,
        }]);
      }
    }).catch(() => {});
    return syncing;
  }

  async function snapshot() {
    const options = await loadOptions();
    const scanMedia = !platform.hasDownloads && options.detectMedia;
    const base = { bypassKey: options.bypassKey, intercept: false, scanMedia };
    // Where downloads can be taken over, that route decides: it knows the size.
    const intercept = options.enabled && options.interceptClicks && Boolean(options.token)
      && !(platform.hasDownloads && options.interceptDownloads);
    if (!intercept) return base;
    const settings = await captureSettings(options);
    if (!settings || !(await isRunning(options))) return base;
    return {
      ...base,
      intercept: true,
      pingAt,
      extensions: settings.captureExtensions,
      disabled: options.disabledSites,
      blocked: settings.captureBlockedSites,
      allowed: settings.captureAllowedSites,
    };
  }

  // Popup.

  async function popupState({ tabId, pageURL }) {
    const options = await loadOptions();
    const host = M.isWebURL(pageURL) ? M.hostOf(pageURL) : "";
    const state = {
      connection: "unpaired",
      enabled: options.enabled,
      host,
      siteDisabled: M.hostListed(host, options.disabledSites),
      media: visibleMedia((await loadMedia())[tabId] ?? []),
      downloads: await loadRecent(),
      sent: (await loadCounts()).sent,
      showLinks: !platform.hasDownloads,
    };
    if (!(await isRunning(options))) return { ...state, connection: "stopped" };
    if (!options.token) return state;
    try {
      const { status, json } = await client.activeJobs(options);
      if (status === 401) return state;
      state.connection = "connected";
      state.downloads = withProgress(state.downloads, json?.jobs);
    } catch {
      pingAt = null;
      state.connection = "stopped";
    }
    return state;
  }

  async function setSiteDisabled(host, disabled) {
    const options = await loadOptions();
    const name = M.normalizeHost(host);
    if (!name) return;
    // Turning a site back on also removes a listed parent domain that covers it.
    const sites = disabled
      ? [...new Set([...options.disabledSites, name])]
      : options.disabledSites.filter((entry) => !M.hostListed(name, [entry]));
    await api.storage.local.set({ disabledSites: sites });
  }

  // Messages. Content scripts may use only the first group.
  const fromContent = {
    snapshot: () => snapshot(),
    bypass(message) {
      bypasses = [...bypasses, { at: now(), url: String(message.url ?? "") }].slice(-10);
    },
    optionContextMenu(message) {
      optionHeldAt = message.held ? now() : null;
    },
    async handoff(message, sender) {
      const options = await loadOptions();
      const settings = await captureSettings(options);
      const url = message.url;
      const referrer = sender.url || sender.tab?.url;
      const rules = {
        disabled: options.disabledSites,
        blocked: settings?.captureBlockedSites,
        allowed: settings?.captureAllowedSites,
      };
      const wanted = options.enabled && options.interceptClicks && settings && M.isWebURL(url)
        && M.matchesCapture(M.fileNameFromURL(url), settings.captureExtensions)
        && M.siteAllowed(referrer, url, rules);
      if (!wanted) return { ok: false };
      // The page follows the link itself unless MacDM has it.
      const { taken } = await send([{ url, referrer }], {
        recall: true, tabId: sender.tab?.id, incognito: sender.tab?.incognito,
      });
      return { ok: taken };
    },
    async media(message, sender) {
      if (sender.tab?.id === undefined || !(await loadOptions()).detectMedia) return;
      const items = (Array.isArray(message.urls) ? message.urls.slice(0, 20) : [])
        .map((url) => ({ url, kind: M.mediaKindFromURL(url) }))
        .filter((item) => item.kind);
      await record(sender.tab.id, items);
    },
  };

  const fromPages = {
    popupState: (message) => popupState(message),
    seen: () => seen().catch(() => {}),
    async setEnabled(message) {
      await api.storage.local.set({ enabled: Boolean(message.enabled) });
    },
    async setSiteDisabled(message) {
      await setSiteDisabled(message.host, Boolean(message.disabled));
    },
    async downloadMedia(message) {
      const item = (await loadMedia())[message.tabId]?.find((m) => m.url === message.url);
      if (!item) return { ok: false };
      return send([{ url: item.url, referrer: message.pageURL, kind: jobKind(item.kind) }], {
        tabId: message.tabId, incognito: message.incognito,
      });
    },
    async pageLinks(message) {
      try {
        return { links: (await downloadableLinks({ id: message.tabId })) ?? [] };
      } catch {
        return { links: [] };
      }
    },
    downloadLink: (message) =>
      send([{ url: message.url, referrer: message.pageURL }], {
        tabId: message.tabId, incognito: message.incognito,
      }),
  };

  function onMessage(message, sender, reply) {
    if (sender.id !== api.runtime.id) return false;
    const ownPage = String(sender.url ?? "").startsWith(api.runtime.getURL(""));
    const handlers = Object.hasOwn(fromContent, message?.type) ? fromContent
      : ownPage && Object.hasOwn(fromPages, message?.type) ? fromPages
      : null;
    if (!handlers) return false;
    Promise.resolve(handlers[message.type](message, sender))
      .then(reply, () => reply(undefined));
    return true;
  }

  function onStorageChanged(changes, area) {
    if (area !== "local") return;
    if (changes.token || changes.port) {
      pingAt = null;
      settingsCache = null;
    }
    if (changes.interceptClicks || changes.detectMedia) syncContentScript();
  }

  // Must register every listener before returning, or a sleeping worker misses events.
  function start() {
    api.runtime.onInstalled.addListener(() => {
      createMenus().catch(() => {});
      syncContentScript();
    });
    api.runtime.onStartup?.addListener(() => syncContentScript());
    api.runtime.onMessage.addListener(onMessage);
    api.contextMenus.onClicked.addListener(onMenu);
    api.storage.onChanged.addListener(onStorageChanged);
    api.permissions.onAdded?.addListener(() => syncContentScript());
    api.permissions.onRemoved?.addListener(() => syncContentScript());
    if (platform.hasDownloads) {
      api.downloads.onDeterminingFilename.addListener((item, suggest) => {
        onDeterminingFilename(item, suggest);
        return true; // suggest() is called later.
      });
    }
    if (platform.hasDownloads) {
      api.webRequest?.onBeforeRequest.addListener(
        (details) => { onRequest(details).catch(() => {}); },
        { urls: ["<all_urls>"], types: ["main_frame", "sub_frame", "other"] },
      );
    }
    if (platform.mediaDetection) {
      api.webRequest?.onHeadersReceived.addListener(
        (details) => { onHeaders(details).catch(() => {}); },
        { urls: ["<all_urls>"], types: ["media", "xmlhttprequest", "object", "other", "main_frame", "sub_frame"] },
        ["responseHeaders"],
      );
    }
    api.tabs.onUpdated?.addListener((tabId, change) => {
      if (change.status === "loading") forget(tabId).catch(() => {});
    });
    api.tabs.onRemoved?.addListener((tabId) => { forget(tabId).catch(() => {}); });
    // Storage holds the token; content scripts have no business reading it.
    api.storage.local.setAccessLevel?.({ accessLevel: "TRUSTED_CONTEXTS" })?.catch?.(() => {});
  }

  return { start, onDeterminingFilename, onMenu, onMessage, onHeaders, syncContentScript };
}
