import { download, equal, flush, item, makeWorld, ok, test, TOKEN } from "./harness.js";

const untouched = (world) => !world.log.some((l) => l.startsWith("cancel"));
const fromPage = { url: "https://example.com/page", tab: { id: 7, url: "https://example.com/page" } };

test("hand-off: POST first, then cancel, erase and a badge", async () => {
  const world = makeWorld();
  const { keep, suggested } = await download(world);
  equal([keep, suggested], [true, 1]);
  equal(world.log, ["settings", "ping", "post", "cancel 5", "erase 5", "suggest"]);
  const post = world.posts()[0];
  equal(post.url, "http://127.0.0.1:47611/v1/jobs");
  equal(post.headers.Authorization, `Bearer ${TOKEN}`);
  equal(post.headers["Content-Type"], "application/json");
  equal(post.redirect, "error");
  equal(post.body, {
    jobs: [{
      url: "https://example.com/files/a.zip", kind: "http", finalUrl: "https://cdn.example.com/x/a.zip",
      filename: "a.zip", referrer: "https://example.com/page", mime: "application/zip", size: 5000,
      userAgent: "TestAgent/1.0",
    }],
    confirm: false,
    browser: "Chrome",
    request: "00000000-0000-4000-8000-000000000001",
  });
  ok(world.requests.every((r) => r.path === "/ping" || r.headers["X-MacDM-Browser"] === "Chrome"));
  equal(world.requests.find((r) => r.path === "/ping").headers, {}, "the ping says nothing");
  equal(world.cookieReads, [], "cookies are not read unless enabled");
  ok(world.badges.some((b) => b.text === "✓"));
  await world.clock.advance(2000);
  equal(world.badges.filter((b) => b.tabId === undefined).pop(), { text: "" });
  ok(world.requests.every((r) => r.url.startsWith("http://127.0.0.1:47611/")));
  ok(world.requests.filter((r) => r.path === "/ping").every((r) => !r.headers.Authorization));
});

test("cookies are read for the download's own URL when enabled", async () => {
  const world = makeWorld({ stored: { sendCookies: true } });
  await download(world);
  equal(world.cookieReads, [{ url: "https://example.com/files/a.zip" }]);
  equal(world.posts()[0].body.jobs[0].cookies, "a=1; b=2");
});

test("incognito downloads send no cookies", async () => {
  const world = makeWorld({ stored: { sendCookies: true } });
  await download(world, item({ incognito: true }));
  equal(world.cookieReads, []);
});

test("a private window never sends the normal profile's cookies, whichever way it asks", async () => {
  const stored = { sendCookies: true, interceptClicks: true };
  const tab = { id: 7, url: "https://h.test/page", incognito: true };
  const world = makeWorld({ stored });
  await world.background.onMenu({ menuItemId: "link", linkUrl: "https://h.test/a.zip" }, tab);
  equal((await world.message({ type: "handoff", url: "https://h.test/b.zip" }, { url: tab.url, tab })).ok, true);
  await world.message({ type: "downloadLink", url: "https://h.test/c.zip", tabId: 7, incognito: true });
  equal(world.posts().length, 3);
  equal(world.cookieReads, []);
});

test("server down: the browser downloads", async () => {
  const world = makeWorld({ server: { ping: "down", settings: "down", post: "down" } });
  equal((await download(world)).suggested, 1);
  ok(untouched(world));
  equal(world.posts().length, 0);
});

test("401: the browser downloads", async () => {
  for (const server of [{ post: 401 }, { settings: 401 }]) {
    const world = makeWorld({ server });
    equal((await download(world)).suggested, 1);
    ok(untouched(world));
  }
});

test("401: a refused token is not sent again", async () => {
  const world = makeWorld({ server: { settings: 401 } });
  await download(world);
  const sent = () => world.requests.filter((r) => r.headers.Authorization).length;
  equal(sent(), 1);
  await world.clock.advance(120000);
  await download(world);
  await world.message({ type: "popupState", tabId: 7 });
  equal(sent(), 1, "no further request carries the refused token");
});

test("other error statuses and an empty reply leave the download", async () => {
  for (const server of [{ post: 200 }, ...[400, 403, 404, 405, 409, 413, 429, 500, 503].map((post) => ({ post })), { ids: [] }, { post: "down" }]) {
    const world = makeWorld({ server });
    equal((await download(world)).suggested, 1);
    ok(untouched(world), JSON.stringify(server));
  }
});

test("already downloading in MacDM: the browser's copy is cancelled", async () => {
  const world = makeWorld({ server: { ids: [], duplicates: ["1"] } });
  await download(world);
  ok(!untouched(world));
});

test("already downloaded with MacDM: the browser keeps its copy while the app asks", async () => {
  const server = { ids: [], completed: ["1"] };
  const world = makeWorld({ server });
  equal((await download(world)).suggested, 1);
  ok(untouched(world));
  // An explicit request has no copy in the browser: the app's question is the answer.
  equal((await world.message({ type: "downloadLink", tabId: 7, url: "https://h.test/a.zip" })).ok, true);
  const safari = makeWorld({ downloads: false, server });
  equal((await safari.message({ type: "handoff", url: "https://h.test/a.zip" }, fromPage)).ok, false);
});

test("jobs the app refused are reported", async () => {
  const world = makeWorld({ server: { rejected: [1] } });
  const result = await world.background.onMenu({ menuItemId: "link", linkUrl: "https://h.test/b.zip" }, { id: 7 });
  equal([result.ok, result.omitted], [true, 1]);
  ok(world.badges.some((b) => b.text === "!"));
});

test("no answer in time: the request is taken back, and one side goes on", async () => {
  for (const kept of [true, false]) {
    const world = makeWorld({ server: { post: "hang", kept } });
    equal((await download(world, item(), 1500)).suggested, 1);
    const [post, withdraw] = world.requests.filter((r) => r.method === "POST");
    equal(withdraw.path, `/requests/${post.body.request}/withdraw`);
    equal(!untouched(world), kept);
  }
});

test("no answer to the withdrawal either: the browser downloads", async () => {
  const world = makeWorld({ server: { post: "hang", withdraw: "hang" } });
  let suggested = 0;
  world.api.downloads.onDeterminingFilename.listeners[0](item(), () => suggested++);
  await world.clock.advance(1500);
  equal(suggested, 0);
  await world.clock.advance(1000);
  equal(suggested, 1);
  ok(untouched(world));
});

test("a download started by a form stays in the browser", async () => {
  const world = makeWorld();
  const request = (method, url) => world.api.webRequest.onBeforeRequest.listeners[0]({ method, url, tabId: 7 });
  request("POST", item().url);
  await flush();
  equal((await download(world)).suggested, 1);
  equal(world.requests, []);
  // Another address, and the same one long after, are ordinary downloads.
  await download(world, item({ url: "https://example.com/b.zip", finalUrl: "https://example.com/b.zip" }));
  equal(world.posts().length, 1);
  await world.clock.advance(600000);
  request("GET", item().url);
  await download(world);
  equal(world.posts().length, 2);
});

test("a form is remembered after the browser stopped the worker", async () => {
  const world = makeWorld({ session: { forms: [{ url: item().url, at: 100000 }] } });
  await download(world);
  equal(world.requests, []);
});

test("timeouts: ping after 300 ms, POST after 1.5 s", async () => {
  for (const [server, limit] of [[{ ping: "hang" }, 300], [{ post: "hang" }, 1500]]) {
    const world = makeWorld({ server });
    let suggested = 0;
    world.api.downloads.onDeterminingFilename.listeners[0](item(), () => suggested++);
    await world.clock.advance(limit - 1);
    equal(suggested, 0, "still waiting");
    await world.clock.advance(1);
    equal(suggested, 1, "released");
    ok(untouched(world));
  }
});

test("the ping is cached for 5 s and the settings for 60 s", async () => {
  const world = makeWorld();
  const count = (kind) => world.log.filter((l) => l === kind).length;
  await download(world);
  await world.clock.advance(4000);
  await download(world);
  equal([count("ping"), count("settings")], [1, 1]);
  await world.clock.advance(2000);
  await download(world);
  equal([count("ping"), count("settings")], [2, 1]);
  await world.clock.advance(60000);
  await download(world);
  equal(count("settings"), 2);
});

test("bypass key held: the browser downloads, once", async () => {
  const world = makeWorld();
  await world.message({ type: "bypass", url: item().url }, fromPage);
  equal((await download(world)).suggested, 1);
  equal(world.requests, []);
  await download(world);
  equal(world.posts().length, 1, "the next download is taken");
});

test("disabled site and small file stay in the browser", async () => {
  for (const [stored, what] of [
    [{ disabledSites: ["example.com"] }, item()],
    [{}, item({ fileSize: 999 })],
    [{ enabled: false }, item()],
    [{ token: "" }, item()],
  ]) {
    const world = makeWorld({ stored });
    equal((await download(world, what)).suggested, 1);
    ok(untouched(world));
    equal(world.posts(), []);
  }
});

test("a failing cancel still releases the download", async () => {
  const world = makeWorld();
  world.api.downloads.cancel = async () => { throw new Error("gone"); };
  equal((await download(world)).suggested, 1);
});

test("context menus are created", async () => {
  const world = makeWorld();
  world.api.runtime.onInstalled.listeners[0]();
  await flush();
  equal(world.menus.map((m) => m.contexts[0]), ["link", "image", "selection", "page"]);
});

test("menu: a link, a magnet link and a refused scheme", async () => {
  const world = makeWorld({ stored: { sendCookies: true } });
  const tab = { id: 7, url: "https://example.com/page" };
  const click = (linkUrl) => world.background.onMenu({ menuItemId: "link", linkUrl, pageUrl: tab.url }, tab);
  await click("https://example.com/b.zip");
  await click("magnet:?xt=urn:btih:abc");
  await click("javascript:alert(1)");
  const jobs = world.posts().map((p) => p.body.jobs[0]);
  equal(jobs.map((j) => j.kind), ["http", "torrent"]);
  equal(jobs[0].referrer, tab.url);
  equal(jobs[1].cookies, undefined);
  equal(world.cookieReads, [{ url: "https://example.com/b.zip" }]);
  ok(world.badges.some((b) => b.text === "!"));
});

test("menu: Option held on the context click asks to confirm", async () => {
  const world = makeWorld();
  await world.message({ type: "optionContextMenu", held: true }, fromPage);
  await world.background.onMenu({ menuItemId: "link", linkUrl: "https://h.test/b.zip" }, { id: 7 });
  equal(world.posts()[0].body.confirm, true);
});

test("menu: selected links and all links always confirm", async () => {
  const links = ["https://h.test/a.zip", "https://h.test/b.r01", "https://h.test/page", "https://h.test/a.zip"];
  const world = makeWorld({ links });
  await world.background.onMenu({ menuItemId: "selection", selectionText: "https://t.test/c" }, { id: 7 });
  await world.background.onMenu({ menuItemId: "page" }, { id: 7 });
  const [selection, page] = world.posts().map((p) => p.body);
  equal(selection.jobs.map((j) => j.url), ["https://t.test/c", ...links.slice(0, 3)]);
  equal(page.jobs.map((j) => j.url), links.slice(0, 2));
  equal([selection.confirm, page.confirm], [true, true]);
});

test("content scripts may not use popup messages, strangers none", async () => {
  const world = makeWorld();
  equal(await world.message({ type: "setEnabled", enabled: false }, fromPage), "ignored");
  equal(await world.message({ type: "snapshot" }, { id: "other" }), "ignored");
  equal(await world.message({ type: "toString" }), "ignored");
  equal(world.data.enabled, undefined);
});

test("Chromium: click interception stays off while downloads are taken over", async () => {
  const world = makeWorld({ stored: { interceptClicks: true } });
  equal((await world.message({ type: "snapshot" }, fromPage)).intercept, false);
  await world.api.storage.local.set({ interceptDownloads: false });
  const snapshot = await world.message({ type: "snapshot" }, fromPage);
  equal([snapshot.intercept, snapshot.pingAt], [true, world.clock.now()]);
});

test("without downloads: clicks are intercepted by default and handed off", async () => {
  const world = makeWorld({ downloads: false });
  equal((await world.message({ type: "snapshot" }, fromPage)).intercept, true);
  const result = await world.message({ type: "handoff", url: "https://h.test/a.zip" }, fromPage);
  equal(result.ok, true);
  equal(world.posts()[0].body.browser, "Safari");
  equal(world.posts()[0].body.jobs[0].referrer, fromPage.url);
  equal((await world.message({ type: "handoff", url: "https://h.test/a.html" }, fromPage)).ok, false);
});

test("without downloads: a failed hand-off is reported to the page", async () => {
  const world = makeWorld({ downloads: false, server: { post: "down" } });
  equal((await world.message({ type: "handoff", url: "https://h.test/a.zip" }, fromPage)).ok, false);
});

test("the content script is registered only while an option needs it", async () => {
  const world = makeWorld();
  await world.background.syncContentScript();
  equal(world.scripts.length, 0);
  await world.api.storage.local.set({ interceptClicks: true });
  await world.background.syncContentScript();
  equal(world.scripts[0].js, ["lib/match.js", "content.js"]);
  await world.api.storage.local.set({ interceptClicks: false });
  await world.background.syncContentScript();
  equal(world.scripts.length, 0);
});

test("media: recorded only when enabled, badge counts direct video, cleared on navigation", async () => {
  const headers = (type) => [{ name: "content-type", value: type }, { name: "content-length", value: "9000000" }];
  const seen = (world, url, type) =>
    world.background.onHeaders({ tabId: 7, url, responseHeaders: headers(type) });
  const off = makeWorld({ mediaDetection: true });
  await seen(off, "https://h.test/v.mp4", "video/mp4");
  equal((await off.message({ type: "popupState", tabId: 7 })).media, []);

  const world = makeWorld({ stored: { detectMedia: true }, mediaDetection: true });
  await seen(world, "https://h.test/v.mp4", "video/mp4");
  await seen(world, "https://h.test/list.m3u8", "application/x-mpegURL");
  equal(world.badges.pop(), { tabId: 7, text: "1" });
  const state = await world.message({ type: "popupState", tabId: 7, pageURL: "https://h.test/p" });
  equal(state.media, [{ url: "https://h.test/v.mp4", kind: "video" }]);
  equal([state.connection, state.jobs.length, state.showLinks], ["connected", 1, false]);
  const sent = await world.message({ type: "downloadMedia", tabId: 7, url: "https://h.test/v.mp4", pageURL: "https://h.test/p" });
  equal(sent.ok, true);
  equal(world.posts()[0].body.jobs[0].kind, "http");
  equal((await world.message({ type: "downloadMedia", tabId: 7, url: "https://h.test/other" })).ok, false);
  world.api.tabs.onUpdated.listeners[0](7, { status: "loading" });
  await flush();
  equal((await world.message({ type: "popupState", tabId: 7 })).media, []);
});

test("media detection is switched off and hidden, whatever was stored", async () => {
  for (const downloads of [true, false]) {
    const world = makeWorld({ stored: { detectMedia: true, interceptClicks: false }, downloads });
    equal(world.api.webRequest.onHeadersReceived.listeners.length, 0);
    await world.background.onHeaders({
      tabId: 7, url: "https://h.test/v.mp4",
      responseHeaders: [{ name: "content-type", value: "video/mp4" }, { name: "content-length", value: "9000000" }],
    });
    equal((await world.message({ type: "popupState", tabId: 7 })).media, []);
    equal((await world.message({ type: "snapshot" }, { tab: { id: 7 }, url: "https://h.test/" })).scanMedia, false);
    await world.background.syncContentScript();
    equal(world.scripts.length, 0);
  }
  ok(/<label id="detectMedia-row" hidden>/.test(readFile("../options.html")));
});

test("popup: connection states and the site switch", async () => {
  const state = (options) => makeWorld(options).message({ type: "popupState", tabId: 7 });
  equal((await state({ server: { ping: "down" } })).connection, "stopped");
  equal((await state({ stored: { token: "" } })).connection, "unpaired");
  equal((await state({ server: { jobs: 401 } })).connection, "unpaired");
  const world = makeWorld({ stored: { disabledSites: ["example.com"] } });
  await world.message({ type: "setSiteDisabled", host: "www.example.com", disabled: false });
  equal(world.data.disabledSites, []);
  await world.message({ type: "setSiteDisabled", host: "www.example.com", disabled: true });
  equal(world.data.disabledSites, ["www.example.com"]);
});
