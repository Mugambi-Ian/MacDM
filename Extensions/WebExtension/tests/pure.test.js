import { equal, ok, test } from "./harness.js";
import { decideLocal, decideWithSettings } from "../lib/decide.js";
import { addMedia, classifyResponse, visibleMedia } from "../lib/media.js";
import { readOptions } from "../lib/options.js";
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
});
