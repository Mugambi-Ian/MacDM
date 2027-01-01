import { equal, ok, test } from "./harness.js";
import { decideLocal, decideWithSettings } from "../lib/decide.js";
import { addMedia, classifyResponse, visibleMedia } from "../lib/media.js";
import { readOptions } from "../lib/options.js";
import {
  addEntry, badgeCount, describe, entryFor, isFresh, isJobId, jobIdOf, noteFor, outcomeOf, readCounts,
  readRecent, relativeTime, showLink, withProgress,
} from "../lib/recent.js";
import { buildJob, buildRequest, byteLength, kindForURL, selectionURLs } from "../lib/request.js";

const M = globalThis.MacDMMatch;
const options = readOptions({ token: "a".repeat(43) }, { interceptClicksByDefault: false });
const settings = { captureExtensions: ["zip", "rar", "7z"], captureMinimumSize: 100, captureAllowedSites: [], captureBlockedSites: [] };
const download = { url: "https://example.com/a.zip", filename: "a.zip", fileSize: 200, referrer: "https://page.test/" };

test("numbered archive volumes follow their set type", () => {
  for (const name of ["a.part01.rar", "a.r00", "a.r123", "a.z01", "a.zip.001", "a.7z.001", "A.R05"]) {
    ok(M.matchesCapture(name, ["rar", "7z", "zip"]), name);
  }
  ok(!M.matchesCapture("a.r00", ["zip"]), "rar not listed");
  ok(!M.matchesCapture("a.7z.001", ["zip", "rar"]), "7z not listed");
  ok(!M.matchesCapture("a.001", ["rar", "7z", "zip"]), "plain split has no type");
  ok(!M.matchesCapture("a.r1", ["rar"]), "one digit");
  ok(!M.matchesCapture("zip", ["zip"]), "no extension");
  ok(M.matchesCapture("a.001", ["001"]), "listed outright");
});

test("hosts match themselves and subdomains only", () => {
  ok(M.hostListed("a.example.com", ["example.com"]));
  ok(M.hostListed("example.com", ["*.Example.com"]));
  ok(M.hostListed("example.com", ["https://example.com:8080/x"]));
  ok(!M.hostListed("badexample.com", ["example.com"]));
  ok(!M.hostListed("example.com", ["a.example.com"]));
  ok(!M.hostListed("", [""]));
});

test("file names from URLs are decoded and never contain a path", () => {
  equal(M.fileNameFromURL("https://h/a%20b.zip?x=1.exe#y"), "a b.zip");
  equal(M.fileNameFromURL("https://h/x%2F..%2Fc.zip"), "c.zip");
  equal(M.fileNameFromURL("https://h/bad%zz.zip"), "bad%zz.zip");
});

test("decision steps 1 to 3 say no in order", () => {
  const reason = (o, i = download, bypassed = false) => decideLocal(i, o, bypassed).reason;
  equal(reason({ ...options, enabled: false, token: "" }), "disabled");
  equal(reason({ ...options, token: "" }), "unpaired");
  equal(reason({ ...options, interceptDownloads: false }), "intercept-off");
  equal(reason(options, download, true), "bypass-key");
  for (const url of ["blob:https://h/1", "data:text/plain,x", "file:///tmp/a.zip"]) {
    equal(reason(options, { ...download, url }), "scheme");
  }
  equal(reason(options), "");
});

test("decision steps 4 to 6", () => {
  const reason = (i = download, o = options, s = settings) => decideWithSettings(i, o, s).reason;
  equal(reason(), "");
  equal(reason(download, { ...options, disabledSites: ["page.test"] }), "site");
  equal(reason(download, options, { ...settings, captureBlockedSites: ["example.com"] }), "site");
  equal(reason(download, options, { ...settings, captureAllowedSites: ["other.test"] }), "site");
  equal(reason(download, options, { ...settings, captureAllowedSites: ["example.com"] }), "");
  equal(reason({ ...download, filename: "a.txt" }), "file-type");
  equal(reason({ ...download, filename: "download" }), "", "extension taken from the URL");
  equal(reason({ ...download, fileSize: 99 }), "size");
  equal(reason({ ...download, fileSize: 100 }), "");
  equal(reason({ ...download, fileSize: -1, totalBytes: 0 }), "", "unknown size");
});

test("jobs keep to the limits of the API", () => {
  equal(buildJob({ url: "file:///etc/passwd" }), null);
  equal(buildJob({ url: "javascript:alert(1)" }), null);
  equal(buildJob({ url: "magnet:?xt=urn:btih:abc", kind: "http" }), null);
  equal(buildJob({ url: "magnet:?xt=urn:btih:abc", cookies: "a=1" }), { url: "magnet:?xt=urn:btih:abc", kind: "torrent" });
  equal(buildJob({ url: "https://h/" + "a".repeat(9000) }), null);
  const long = buildJob({ url: "https://h/a.zip", filename: "é".repeat(5000), cookies: "c".repeat(17000), referrer: "about:blank", size: -1 });
  equal(long, { url: "https://h/a.zip", kind: "http" });
  ok(buildJob({ url: "https://h/a", cookies: "c".repeat(16000) }).cookies);
  equal(kindForURL("ftp://h/a"), null);
  equal(byteLength("aé€😀"), 10);
});

test("requests hold at most 200 jobs and 256 KiB, and confirm long lists", () => {
  const job = (n) => ({ url: `https://h/${n}`, kind: "http" });
  const list = (count) => Array.from({ length: count }, (_, n) => job(n));
  equal(buildRequest(list(10), { browser: "Chrome" }).body.confirm, false);
  equal(buildRequest(list(11), { browser: "Chrome" }).body.confirm, true);
  const many = buildRequest(list(250), { browser: "Chrome" });
  equal([many.body.jobs.length, many.omitted], [200, 50]);
  const big = buildRequest(Array.from({ length: 60 }, () => ({ url: "https://h/", cookies: "c".repeat(8000) })), { browser: "Chrome" });
  ok(byteLength(JSON.stringify(big.body)) <= 256 * 1024);
  ok(big.omitted > 0);
});

test("selected text and links are collected once", () => {
  equal(
    selectionURLs("see https://a.test/x.zip, and (http://b.test/y).", ["https://a.test/x.zip", "mailto:a@b.test", "https://c.test/"]),
    ["https://a.test/x.zip", "http://b.test/y", "https://c.test/"],
  );
});

test("media is recognised by path, type and length", () => {
  const h = (type, extra = []) => [{ name: "Content-Type", value: type }, ...extra];
  const length = (n) => [{ name: "Content-Length", value: String(n) }];
  equal(classifyResponse("https://h/a.m3u8?x", []), "hls");
  equal(classifyResponse("https://h/a.mpd", []), "dash");
  equal(classifyResponse("https://h/a", h("application/x-mpegURL")), "hls");
  equal(classifyResponse("https://h/a", h("application/vnd.apple.mpegurl; charset=utf-8")), "hls");
  equal(classifyResponse("https://h/a", h("application/dash+xml")), "dash");
  equal(classifyResponse("https://h/a", h("video/mp4", length(2000000))), "video");
  equal(classifyResponse("https://h/a", h("video/mp4", length(500))), null);
  equal(classifyResponse("https://h/a", h("video/mp4", [{ name: "Content-Range", value: "bytes 0-1/3000000" }])), "video");
  equal(classifyResponse("https://h/a.ts", h("video/mp2t", length(2000000))), null);
  equal(classifyResponse("https://h/a.m4s", h("video/mp4", length(2000000))), null);
  equal(classifyResponse("blob:https://h/1", h("video/mp4", length(2000000))), null);
});

test("20 media items are kept and playlists stay hidden", () => {
  let list = [];
  for (let n = 0; n < 25; n++) list = addMedia(list, { url: `u${n}`, kind: n % 2 ? "hls" : "video" });
  list = addMedia(list, { url: "u24", kind: "video" });
  equal([list.length, list[0].url], [20, "u5"]);
  ok(visibleMedia(list).every((m) => m.kind === "video"));
  equal(visibleMedia(list, true).length, 20);
});

test("options default by platform and reject bad values", () => {
  equal(readOptions({}, { interceptClicksByDefault: false }).interceptClicks, false);
  equal(readOptions({}, { interceptClicksByDefault: true }).interceptClicks, true);
  const read = readOptions({ token: "bad token\r\n", port: 99999, bypassKey: "x", disabledSites: ["https://A.test/", ""] }, {});
  equal([read.token, read.port, read.bypassKey, read.disabledSites], ["", 47611, "alt", ["a.test"]]);
  equal([readOptions({}, {}).showPageNote, readOptions({ showPageNote: false }, {}).showPageNote], [true, false]);
  equal(readOptions({ showPageNote: "no" }, {}).showPageNote, true);
});

const JOB = "0a1b2c3d-0000-4000-8000-00000000abcd";

test("recent: what became of a request", () => {
  const outcome = (ok, taken, omitted) => outcomeOf({ ok, taken, omitted });
  equal([outcome(true, true, 0), outcome(true, false, 0), outcome(true, true, 2), outcome(false, false, 0)],
    ["sent", "asked", "partial", "failed"]);
});

test("recent: a row names the file or counts the links, and never holds an address", () => {
  equal(describe([{ url: "https://dl.h.test/a/b%20c.zip?token=1#x" }]), { name: "b c.zip" });
  equal(describe([{ url: "https://h.test/get?id=5", filename: "/tmp/Real Name.iso" }]), { name: "Real Name.iso" });
  equal(describe([{ url: "https://h.test/" }]), { name: "h.test" });
  equal(describe([{ url: "magnet:?xt=urn:btih:abc&dn=Some+Film%20%281080p%29&tr=x" }]), { name: "Some Film (1080p)" });
  equal(describe([{ url: "magnet:?xt=urn:btih:abc" }]), { name: "Magnet link" });
  equal(describe([{ url: "magnet:?xt=urn:btih:abc&dn=%zz" }]).name, "Magnet link");
  const links = Array.from({ length: 12 }, (_, n) => ({ url: `https://cdn.test/${n}.zip`, referrer: "https://page.test/list?q=1" }));
  equal(describe(links), { name: "12 links" });
  equal(Object.keys(describe(links.map(({ url }) => ({ url })))), ["name"]);
  equal(describe([{ url: `https://h.test/${"a".repeat(500)}.zip` }]).name.length, 200);
});

test("recent: an entry keeps the id of one sent download only", () => {
  const sent = { ok: true, taken: true, omitted: 0, id: JOB };
  equal(entryFor([{ url: "https://h.test/a.zip" }], sent, 5), { name: "a.zip", at: 5, outcome: "sent", id: JOB });
  equal(entryFor([{ url: "https://h.test/a.zip" }], { ...sent, taken: false }, 5).id, undefined);
  equal(entryFor([{ url: "https://h.test/a.zip" }], { ...sent, id: "1" }, 5).id, undefined);
  const batch = entryFor([{ url: "https://h.test/a.zip" }, { url: "https://h.test/b.zip" }], sent, 5);
  equal([batch.name, batch.count], ["2 links", 2]);
  equal(jobIdOf(1, { ids: [JOB] }), JOB);
  equal(jobIdOf(1, { ids: [], duplicates: [JOB] }), JOB);
  for (const json of [{ ids: [JOB, JOB] }, { ids: [JOB], duplicates: [JOB] }, { completed: [JOB] }, { ids: "x" }, null]) {
    equal(jobIdOf(1, json), undefined);
  }
  equal(jobIdOf(2, { ids: [JOB] }), undefined);
});

test("recent: only an id of MacDM's kind goes into a link to the app", () => {
  ok(isJobId(JOB) && isJobId(JOB.toUpperCase()));
  for (const bad of ["", "1", `${JOB}&url=https://x.test/`, ` ${JOB}`, `${JOB}\n`, JOB.replace("a", "g"), 5, null]) {
    ok(!isJobId(bad), String(bad));
    equal(showLink(bad), "macdm://show");
  }
  equal([showLink(JOB), showLink()], [`macdm://show?id=${JOB}`, "macdm://show"]);
});

test("recent: five rows are kept, newest first, and stored rows are checked", () => {
  let list = [];
  for (let n = 0; n < 7; n++) list = addEntry(list, { name: `f${n}`, at: n, outcome: "sent" });
  equal(list.map((e) => e.name), ["f6", "f5", "f4", "f3", "f2"]);
  equal(readRecent(list), list);
  equal(readRecent([
    { name: "a", host: "h.test", at: 1, outcome: "sent", id: JOB, count: 1, url: "https://h/a?secret", cookies: "c" },
    { name: "b", at: 2, outcome: "asked", id: "bad", count: 12 },
    { name: "c", at: 3, outcome: "done" }, { name: 5, at: 3, outcome: "sent" },
    { name: "d", at: "3", outcome: "sent" }, null, "x",
  ]), [{ name: "a", at: 1, outcome: "sent", id: JOB }, { name: "b", at: 2, outcome: "asked", count: 12 }]);
  equal([readRecent(undefined), readRecent({})], [[], []]);
});

test("recent: counts and what the badge writes", () => {
  equal(readCounts({ sent: 5, unseen: 2 }), { sent: 5, unseen: 2 });
  equal([readCounts(), readCounts({ sent: -1, unseen: 1.5 }), readCounts("x")].map((c) => [c.sent, c.unseen]), [[0, 0], [0, 0], [0, 0]]);
  equal([0, 1, 12, 99, 100, 5000].map(badgeCount), ["", "1", "12", "99", "99+", "99+"]);
});

test("recent: rows take the progress of the app's active downloads", () => {
  const rows = [
    { name: "a", at: 1, outcome: "sent", id: JOB },
    { name: "b", at: 2, outcome: "sent", id: JOB.replace("0a", "0b") },
    { name: "c", at: 3, outcome: "asked" },
  ];
  const job = (status, fraction) => ({ id: JOB.toUpperCase(), name: "a", status, fraction });
  equal(withProgress(rows, [job("running", 0.25), { id: "other" }, null]).map((r) => [r.activity, r.fraction]),
    [["Downloading", 0.25], [undefined, undefined], [undefined, undefined]]);
  equal(["queued", "waiting", "paused", "processing", "new"].map((s) => withProgress(rows, [job(s, 2)])[0].activity),
    ["Waiting", "Waiting", "Paused", "Finishing", "Downloading"]);
  equal([withProgress(rows, [job("running", 2)])[0].fraction, withProgress(rows, [job("running")])[0].fraction], [1, null]);
  equal([withProgress(rows, undefined), withProgress(rows, "x")], [rows, rows]);
});

test("recent: times are said roughly, and the newest stands out for 10 s", () => {
  const ago = (ms) => relativeTime(1000000 - ms, 1000000);
  equal([0, 59999, 60000, 119999, 59 * 60000, 3600000, 23 * 3600000, 24 * 3600000, 72 * 3600000, -5000].map(ago),
    ["just now", "just now", "1 min ago", "1 min ago", "59 min ago", "1 hr ago", "23 hr ago", "yesterday", "3 days ago", "just now"]);
  equal([isFresh({ at: 1000 }, 10999), isFresh({ at: 1000 }, 11000)], [true, false]);
});

test("recent: the page is told of what went to MacDM only", () => {
  const entry = (outcome) => ({ name: "12 links", at: 1, outcome });
  equal(noteFor(entry("sent")), { title: "Downloading", detail: "12 links", tone: "sent" });
  equal(noteFor(entry("asked")), { title: "MacDM is asking you", detail: "12 links", tone: "asked" });
  equal([noteFor(entry("partial")), noteFor(entry("failed"))], [null, null]);
});
