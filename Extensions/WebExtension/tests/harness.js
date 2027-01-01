// A very small test harness and the mocks for chrome.* and fetch.
import { createBackground } from "../lib/background-core.js";
import { createPlatform } from "../platform.js";

export const results = { passed: 0, failed: 0 };
const tests = [];
export const test = (name, run) => tests.push({ name, run });

export async function runAll() {
  for (const { name, run } of tests) {
    try {
      await run();
      results.passed++;
    } catch (error) {
      results.failed++;
      print(`FAIL ${name}: ${error.message}\n${error.stack}`);
    }
  }
}

export function equal(actual, expected, label = "") {
  const a = JSON.stringify(actual);
  const b = JSON.stringify(expected);
  if (a !== b) throw new Error(`${label} expected ${b}, got ${a}`);
}
export const ok = (value, label = "expected truth") => {
  if (!value) throw new Error(label);
};

export const flush = async () => {
  for (let i = 0; i < 200; i++) await null;
};

export function fakeClock() {
  let time = 100000;
  let next = 1;
  const timers = new Map();
  return {
    now: () => time,
    setTimeout(run, ms) {
      timers.set(next, { at: time + ms, run });
      return next++;
    },
    clearTimeout: (id) => timers.delete(id),
    async advance(ms) {
      await flush();
      time += ms;
      for (const [id, timer] of [...timers]) {
        if (timer.at <= time) {
          timers.delete(id);
          timer.run();
        }
      }
      await flush();
    },
  };
}

const event = () => {
  const listeners = [];
  return { listeners, addListener: (listener) => listeners.push(listener) };
};

export const TOKEN = "test-token_0123456789abcdef";
export const SETTINGS = {
  captureExtensions: ["zip", "rar", "iso"],
  captureMinimumSize: 1000,
  captureAllowedSites: [],
  captureBlockedSites: [],
};

// `server` values: a status number, "down", or "hang". The bodies are those of the app's server.
// `page`: "content" has the content script, "open" can be scripted, "closed" refuses both.
export function makeWorld({
  stored = {}, downloads = true, server = {}, settings = SETTINGS, links = [], session = {}, mediaDetection,
  page = "open", colors = true, jobs,
} = {}) {
  const log = [];
  const requests = [];
  const badges = [];
  const painted = [];
  const notes = [];
  const cookieReads = [];
  const data = { token: TOKEN, ...stored };
  const menus = [];
  const scripts = [];
  const changed = event();
  const replies = { ping: 200, post: 201, settings: 200, jobs: 200, withdraw: 200, kept: false, ids: ["1"], duplicates: [], ...server };
  const api = {
    runtime: {
      id: "me",
      getURL: (path) => `chrome-extension://me/${path}`,
      onInstalled: event(),
      onStartup: event(),
      onMessage: event(),
    },
    storage: {
      local: {
        get: async () => ({ ...data }),
        set: async (values) => {
          Object.assign(data, values);
          const changes = Object.fromEntries(Object.keys(values).map((k) => [k, {}]));
          changed.listeners.forEach((l) => l(changes, "local"));
        },
      },
      session: { get: async () => ({ ...session }), set: async (v) => Object.assign(session, v) },
      onChanged: changed,
    },
    action: { setBadgeText: async (b) => badges.push(b) },
    tabs: {
      query: async () => [{ id: 7 }],
      // Resolves with the content script's answer; rejects where there is none.
      sendMessage: async (tabId, message, target) => {
        if (page !== "content") throw new Error("Could not establish connection.");
        notes.push({ by: "message", tabId, frameId: target?.frameId, ...message });
        return true;
      },
      onUpdated: event(),
      onRemoved: event(),
    },
    contextMenus: {
      removeAll: async () => menus.splice(0),
      create: (menu) => menus.push(menu),
      onClicked: event(),
    },
    cookies: {
      getAll: async (query) => {
        cookieReads.push(query);
        return [{ name: "a", value: "1" }, { name: "b", value: "2" }];
      },
    },
    permissions: { contains: async () => true, onAdded: event(), onRemoved: event() },
    scripting: {
      executeScript: async (details) => {
        if (details.func !== globalThis.MacDMNote) return [{ result: links }];
        if (page === "closed") throw new Error("Cannot access contents of the page.");
        notes.push({ by: "script", tabId: details.target.tabId, frameIds: details.target.frameIds, note: details.args[0] });
        return [{ result: true }];
      },
      getRegisteredContentScripts: async () => [...scripts],
      registerContentScripts: async (list) => scripts.push(...list),
      unregisterContentScripts: async () => scripts.splice(0),
    },
    webRequest: { onHeadersReceived: event(), onBeforeRequest: event() },
  };
  if (colors) {
    api.action.setBadgeBackgroundColor = async (c) => painted.push(c);
    api.action.setBadgeTextColor = async () => {};
  }
  if (downloads) {
    api.downloads = {
      onDeterminingFilename: event(),
      cancel: async (id) => log.push(`cancel ${id}`),
      erase: async (query) => log.push(`erase ${query.id}`),
    };
  }
  const answer = (status, json) => ({ status, json: async () => json });
  const fetch = (url, init) => {
    const path = url.replace(/^http:\/\/127\.0\.0\.1:\d+\/v1/, "");
    requests.push({ url, path, ...init, body: init.body && JSON.parse(init.body) });
    const kind = path === "/ping" ? "ping" : path === "/settings/capture" ? "settings"
      : path.endsWith("/withdraw") ? "withdraw" : init.method === "POST" ? "post" : "jobs";
    log.push(kind);
    const status = replies[kind];
    if (status === "down") return Promise.reject(new TypeError("refused"));
    if (status === "hang") return new Promise(() => {});
    const bodies = {
      ping: { app: "MacDM", api: 1 },
      settings,
      post: { ids: replies.ids, duplicates: replies.duplicates, completed: replies.completed, rejected: replies.rejected },
      withdraw: { kept: replies.kept },
      jobs: { jobs: jobs ?? [{ id: "1", name: "file.zip", fraction: 0.5, bytesPerSecond: 10, status: "running" }] },
    };
    return Promise.resolve(answer(status, status < 300 ? bodies[kind] : {}));
  };
  const clock = fakeClock();
  let ids = 0;
  const randomUUID = () => `00000000-0000-4000-8000-${String(++ids).padStart(12, "0")}`;
  const platform = createPlatform(api, { userAgent: "TestAgent/1.0" });
  if (mediaDetection !== undefined) platform.mediaDetection = mediaDetection;
  const background = createBackground({ platform, fetch, ...clock, randomUUID });
  background.start();
  const message = (body, sender = {}) =>
    new Promise((resolve) => {
      const full = { id: "me", url: "chrome-extension://me/popup.html", ...sender };
      if (!api.runtime.onMessage.listeners[0](body, full, resolve)) resolve("ignored");
    });
  const posts = () => requests.filter((r) => r.method === "POST" && r.path === "/jobs");
  // What the toolbar button shows where no tab has a badge of its own, and on which colour.
  const badge = () => badges.filter((b) => b.tabId === undefined).pop()?.text ?? "";
  const badgeColor = () => painted.filter((c) => c.tabId === undefined).pop()?.color;
  return {
    api, background, clock, log, requests, posts, badges, badge, badgeColor, notes, session, cookieReads, data,
    menus, scripts, message,
  };
}

export const item = (extra = {}) => ({
  id: 5,
  url: "https://example.com/files/a.zip",
  finalUrl: "https://cdn.example.com/x/a.zip",
  filename: "a.zip",
  referrer: "https://example.com/page",
  mime: "application/zip",
  fileSize: 5000,
  ...extra,
});

// Runs the listener as the browser would and reports how often suggest() was called.
export async function download(world, what = item(), wait = 0) {
  let suggested = 0;
  const listener = world.api.downloads.onDeterminingFilename.listeners[0];
  const keep = listener(what, () => {
    suggested++;
    world.log.push("suggest");
  });
  await flush();
  if (wait) await world.clock.advance(wait);
  return { keep, suggested };
}
