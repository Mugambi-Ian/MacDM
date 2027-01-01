import { download, equal, flush, item, makeWorld, ok, test, TOKEN } from "./harness.js";
import { BADGE_COLORS, BADGE_TIME } from "../lib/background-core.js";

const untouched = (world) => !world.log.some((l) => l.startsWith("cancel"));
const fromPage = { url: "https://example.com/page", tab: { id: 7, url: "https://example.com/page" } };
const JOB = "0A1B2C3D-0000-4000-8000-00000000ABCD";
const zips = (count) => Array.from({ length: count }, (_, n) => `https://h.test/${n}.zip`);
const linkMenu = (world, linkUrl, tab = { id: 7, url: "https://h.test/page" }) =>
  world.background.onMenu({ menuItemId: "link", linkUrl, pageUrl: tab.url }, tab);
const popup = (world) => world.message({ type: "popupState", tabId: 7 });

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
  equal([world.badge(), world.badgeColor()], ["1", BADGE_COLORS.sent]);
  await world.clock.advance(60000);
  equal(world.badge(), "1", "the count stays until it was looked at");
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
  equal(world.scripts[0].js, ["lib/match.js", "lib/toast.js", "content.js"]);
  await world.api.storage.local.set({ interceptClicks: false });
  await world.background.syncContentScript();
  equal(world.scripts.length, 0);
});

test("a content script registered by an earlier version is registered anew", async () => {
  const world = makeWorld({ stored: { interceptClicks: true } });
  world.scripts.push({ id: "macdm-content", js: ["lib/match.js", "content.js"] });
  await world.background.syncContentScript();
  equal(world.scripts.map((s) => s.js), [["lib/match.js", "lib/toast.js", "content.js"]]);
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
  equal([state.connection, state.downloads, state.showLinks], ["connected", [], false]);
  const sent = await world.message({ type: "downloadMedia", tabId: 7, url: "https://h.test/v.mp4", pageURL: "https://h.test/p" });
  equal(sent.ok, true);
  equal(world.posts()[0].body.jobs[0].kind, "http");
  equal((await world.message({ type: "downloadMedia", tabId: 7, url: "https://h.test/other" })).ok, false);
  world.api.tabs.onUpdated.listeners[0](7, { status: "loading" });
  await flush();
  equal((await world.message({ type: "popupState", tabId: 7 })).media, []);
  equal(world.badges.pop(), { tabId: 7, text: null }, "the tab shows the general badge again");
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
  ok(/<div class="row" id="detectMedia-row" hidden>/.test(readFile("../options.html")));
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

// What the owner is told: the count on the badge, the popup's "Downloads" rows, the note on the page.

test("badge: counts what was sent, a batch by its links, until the popup is opened", async () => {
  const world = makeWorld({ links: zips(12) });
  await world.background.onMenu({ menuItemId: "page" }, { id: 7, url: "https://h.test/page" });
  equal([world.badge(), world.badgeColor()], ["12", BADGE_COLORS.sent]);
  equal(world.session.counts, { sent: 12, unseen: 12 });
  await linkMenu(world, "magnet:?xt=urn:btih:abc");
  equal(world.badge(), "13");
  await world.message({ type: "seen" });
  equal(world.badge(), "");
  equal(world.session.counts, { sent: 13, unseen: 0 });
  equal(await world.message({ type: "seen" }, fromPage), "ignored", "a page cannot say it");
});

test("badge: the count outlives the worker, and shows 99+ above 99", async () => {
  const world = makeWorld();
  await download(world);
  await download(world);
  const woken = makeWorld({ session: world.session });
  await download(woken);
  equal([woken.badge(), woken.session.counts], ["3", { sent: 3, unseen: 3 }]);
  const many = makeWorld({ session: { counts: { sent: 120, unseen: 99 } } });
  await download(many);
  equal(many.badge(), "99+");
  const odd = makeWorld({ session: { counts: { sent: "x", unseen: -4 } } });
  await download(odd);
  equal(odd.badge(), "1");
});

test("badge: downloads that arrive together are all counted and kept", async () => {
  const world = makeWorld({ downloads: false });
  await Promise.all(zips(4).map((url) => world.message({ type: "handoff", url }, fromPage)));
  equal([world.badge(), world.session.counts.sent, world.data.recent.length], ["4", 4, 4]);
});

test("badge: a failure shows a red ! for 4 s, then the count again", async () => {
  const world = makeWorld();
  await download(world);
  await linkMenu(world, "javascript:alert(1)");
  equal([world.badge(), world.badgeColor()], ["!", BADGE_COLORS.failed]);
  await world.clock.advance(BADGE_TIME - 1);
  equal(world.badge(), "!");
  await world.clock.advance(1);
  equal([BADGE_TIME, world.badge(), world.badgeColor()], [4000, "1", BADGE_COLORS.sent]);
  const down = makeWorld({ server: { post: "down" } });
  await linkMenu(down, "https://h.test/a.zip");
  await down.clock.advance(BADGE_TIME);
  equal([down.badge(), down.session.counts], ["", undefined]);
});

test("badge: some of a batch refused counts the others and shows !", async () => {
  const world = makeWorld({ links: zips(3), server: { rejected: [1] } });
  await world.background.onMenu({ menuItemId: "page" }, { id: 7 });
  equal(world.badge(), "!");
  await world.clock.advance(BADGE_TIME);
  equal(world.badge(), "2");
});

test("badge: a browser without badge colours still shows the text", async () => {
  const world = makeWorld({ colors: false });
  await download(world);
  equal([world.badge(), world.badgeColor()], ["1", undefined]);
});

test("badge: a tab's media count shows only while nothing is unseen", async () => {
  const world = makeWorld({ stored: { detectMedia: true }, mediaDetection: true });
  const headers = [{ name: "content-type", value: "video/mp4" }, { name: "content-length", value: "9000000" }];
  await world.background.onHeaders({ tabId: 7, url: "https://h.test/v.mp4", responseHeaders: headers });
  const onTab = () => world.badges.filter((b) => b.tabId === 7).pop().text;
  equal(onTab(), "1");
  await download(world);
  await download(world);
  equal([world.badge(), onTab()], ["2", "2"]);
  await world.message({ type: "seen" });
  equal([world.badge(), onTab()], ["", "1"]);
});

test("private windows: nothing is counted or kept, the badge shows a sign for 4 s", async () => {
  const tab = { id: 7, url: "https://h.test/page", incognito: true };
  const world = makeWorld({ stored: { interceptClicks: true } });
  await download(world, item({ incognito: true }));
  equal([world.badge(), world.badgeColor()], ["✓", BADGE_COLORS.sent]);
  await linkMenu(world, "https://h.test/a.zip", tab);
  await world.message({ type: "handoff", url: "https://h.test/b.zip" }, { url: tab.url, tab });
  await world.message({ type: "downloadLink", url: "https://h.test/c.zip", tabId: 7, incognito: true });
  equal(world.posts().length, 4);
  await world.clock.advance(BADGE_TIME);
  equal([world.badge(), world.session.counts, world.data.recent], ["", undefined, undefined]);
  equal((await popup(world)).downloads, []);
});

test("downloads: the five latest stay with the profile, by name only", async () => {
  const world = makeWorld({ server: { ids: [JOB] } });
  await download(world, item({ url: "https://example.com/files/a.zip?key=secret", referrer: "https://example.com/page?q=1" }));
  await world.clock.advance(1000);
  for (const url of zips(5)) await linkMenu(world, url);
  const rows = world.data.recent;
  equal(rows.map((r) => r.name), ["4.zip", "3.zip", "2.zip", "1.zip", "0.zip"]);
  equal(rows[0], { name: "4.zip", at: world.clock.now(), outcome: "sent", id: JOB });
  ok(!/https?:|secret|page|\?/.test(JSON.stringify(world.data.recent)), "no address is kept");
  // The browser was closed and opened again: the rows are there, the count is not.
  const later = makeWorld({ stored: world.data, server: { jobs: 200 }, jobs: [] });
  const state = await popup(later);
  equal([state.downloads.length, state.downloads[0].name, state.sent], [5, "4.zip", 0]);
});

test("downloads: a taken-over download is a row with its name, and MacDM's id of it", async () => {
  const world = makeWorld({ server: { ids: [], duplicates: [JOB] } });
  await download(world, item({ filename: "/Users/me/Downloads/Report.zip" }));
  equal(world.data.recent, [{ name: "Report.zip", at: world.clock.now(), outcome: "sent", id: JOB }]);
});

test("downloads: a batch, a question, a failure and an odd id have no id", async () => {
  const batch = makeWorld({ links: zips(12), server: { ids: [] } });
  await batch.background.onMenu({ menuItemId: "page" }, { id: 7, url: "https://page.test/list" });
  equal(batch.data.recent, [{ name: "12 links", at: batch.clock.now(), outcome: "asked", count: 12 }]);
  const asked = makeWorld({ server: { ids: [], completed: [JOB] } });
  await linkMenu(asked, "https://h.test/a.zip");
  equal([asked.data.recent[0].outcome, asked.data.recent[0].id], ["asked", undefined]);
  const failed = makeWorld({ server: { post: 503 } });
  await linkMenu(failed, "https://h.test/a.zip");
  equal([failed.data.recent[0].outcome, failed.data.recent[0].id], ["failed", undefined]);
  for (const ids of [["1"], [JOB, JOB], ["macdm://show?id=x"]]) {
    const odd = makeWorld({ server: { ids } });
    await linkMenu(odd, "https://h.test/a.zip");
    equal([odd.data.recent[0].outcome, odd.data.recent[0].id], ["sent", undefined]);
  }
  const refused = makeWorld({ links: zips(3), server: { rejected: [1] } });
  await refused.background.onMenu({ menuItemId: "page" }, { id: 7 });
  equal([refused.data.recent[0].name, refused.data.recent[0].outcome], ["3 links", "partial"]);
});

test("downloads: every way of sending adds a row; what is not sent adds none", async () => {
  const world = makeWorld({ downloads: false });
  await linkMenu(world, "https://h.test/menu.zip");
  await world.message({ type: "handoff", url: "https://h.test/click.zip" }, fromPage);
  await world.message({ type: "downloadLink", url: "https://h.test/popup.zip", tabId: 7 });
  await world.message({ type: "handoff", url: "https://h.test/page.html" }, fromPage);
  await linkMenu(world, "javascript:alert(1)");
  equal(world.data.recent.map((r) => r.name), ["popup.zip", "click.zip", "menu.zip"]);
  const chromium = makeWorld();
  await download(chromium, item({ fileSize: 999 }));
  equal(chromium.data.recent, undefined, "a download the browser keeps is not a row");
});

test("popup: rows show the progress of downloads the app lists as active, and the session's count", async () => {
  const jobs = [{ id: JOB.toLowerCase(), name: "a.zip", fraction: 0.42, bytesPerSecond: 10, status: "running" }];
  const world = makeWorld({ server: { ids: [JOB] }, jobs });
  await download(world);
  await linkMenu(world, "magnet:?xt=urn:btih:abc&dn=Some+Film");
  const state = await popup(world);
  equal(state.sent, 2);
  equal(state.downloads.map((d) => [d.name, d.host, d.activity, d.fraction]), [
    ["Some Film", undefined, "Downloading", 0.42],
    ["a.zip", undefined, "Downloading", 0.42],
  ]);
  equal(state.jobs, undefined, "the app's other downloads are not listed");
  equal(world.log.filter((l) => l === "jobs").length, 1, "one request, as before");
  const stopped = makeWorld({ stored: world.data, server: { ping: "down" } });
  equal((await popup(stopped)).downloads.map((d) => d.activity), [undefined, undefined]);
});

test("note: the content script is asked first, in the page itself", async () => {
  const world = makeWorld({ page: "content" });
  await linkMenu(world, "https://h.test/a.zip");
  await flush();
  equal(world.notes, [{
    by: "message", tabId: 7, frameId: 0, type: "note",
    note: { title: "Downloading", detail: "a.zip", tone: "sent" },
  }]);
});

test("note: without a content script the page is scripted; without access nothing happens", async () => {
  const world = makeWorld({ links: zips(12), server: { ids: [] } });
  await world.background.onMenu({ menuItemId: "page" }, { id: 9, url: "https://h.test/page" });
  await flush();
  equal(world.notes, [{
    by: "script", tabId: 9, note: { title: "MacDM is asking you", detail: "12 links", tone: "asked" },
  }]);
  const closed = makeWorld({ page: "closed" });
  equal((await linkMenu(closed, "https://h.test/a.zip")).ok, true);
  await flush();
  equal([closed.notes, closed.badge()], [[], "1"]);
});

test("note: a taken-over download is noted in the tab in front, unless only one of them is private", async () => {
  const world = makeWorld();
  await download(world);
  equal(world.notes.map((n) => [n.tabId, n.note.detail]), [[7, "a.zip"]]);
  const mixed = makeWorld();
  await download(mixed, item({ incognito: true }));
  equal(mixed.notes, []);
  const both = makeWorld();
  both.api.tabs.query = async () => [{ id: 3, incognito: true }];
  await download(both, item({ incognito: true }));
  equal(both.notes.map((n) => n.tabId), [3]);
});

test("note: none when it is switched off, and none for what was not sent", async () => {
  const off = makeWorld({ stored: { showPageNote: false } });
  await download(off);
  await linkMenu(off, "https://h.test/a.zip");
  await flush();
  equal([off.notes, off.badge()], [[], "2"]);
  const failed = makeWorld({ server: { post: "down" } });
  await linkMenu(failed, "https://h.test/a.zip");
  const refused = makeWorld({ links: zips(3), server: { rejected: [1] } });
  await refused.background.onMenu({ menuItemId: "page" }, { id: 7 });
  await flush();
  equal([failed.notes, refused.notes], [[], []]);
});
