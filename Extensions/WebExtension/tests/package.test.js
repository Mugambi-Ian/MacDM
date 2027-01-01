// Structural checks of the shipped folder.
import { equal, ok, test } from "./harness.js";

const file = (path) => readFile(`../${path}`);
const manifest = JSON.parse(file("manifest.json"));
const SOURCES = [
  "background.js", "content.js", "platform.js", "popup.js", "options.js", "popup.html", "options.html",
  "ui.css", "lib/api.js", "lib/background-core.js", "lib/decide.js", "lib/match.js", "lib/media.js",
  "lib/options.js", "lib/recent.js", "lib/request.js", "lib/toast.js",
];
const PAGES = ["popup.html", "options.html"];

test("manifest permissions are exactly those of spec/07 section 4.1", () => {
  equal(manifest.manifest_version, 3);
  equal(manifest.permissions, ["downloads", "contextMenus", "storage", "activeTab", "scripting", "webRequest"]);
  equal(manifest.optional_permissions, ["cookies"]);
  equal(manifest.host_permissions, ["http://127.0.0.1/*"]);
  equal(manifest.optional_host_permissions, ["<all_urls>"]);
  for (const key of ["content_scripts", "externally_connectable", "web_accessible_resources"]) {
    equal(manifest[key], undefined, key);
  }
});

test("manifest has a strict content security policy", () => {
  const policy = manifest.content_security_policy.extension_pages;
  ok(policy.startsWith("default-src 'none';"));
  ok(policy.includes("script-src 'self';"));
  ok(policy.includes("connect-src http://127.0.0.1:*;"));
  ok(!/unsafe|https:|data:|blob:/.test(policy));
});

test("files named by the manifest and pages exist", () => {
  const icons = { ...manifest.icons, ...manifest.action.default_icon };
  for (const [size, path] of Object.entries(icons)) {
    const bytes = readFile(`../${path}`, "binary");
    equal([bytes[1], bytes[2], bytes[3]], [80, 78, 71], path);
    equal((bytes[18] << 8) | bytes[19], Number(size), path);
  }
  file(manifest.background.service_worker);
  equal(manifest.background.type, "module");
  file(manifest.action.default_popup);
  file(manifest.options_ui.page);
});

test("sources contain no dynamic code, logging, markup injection or outside addresses", () => {
  for (const path of SOURCES) {
    const text = file(path);
    ok(!/\beval\s*\(|new Function|\bimport\s*\(|innerHTML|insertAdjacentHTML|document\.write/.test(text), path);
    ok(!/console\./.test(text), `${path} logs`);
    const urls = text.match(/\b(?:https?|wss?):\/\/[^\s"'`)]+/g) ?? [];
    ok(urls.every((url) => url.startsWith("http://127.0.0.1:")), `${path}: ${urls}`);
  }
});

test("pages name only files that ship, and nothing the content security policy refuses", () => {
  for (const page of PAGES) {
    const text = file(page);
    const named = [...text.matchAll(/\b(?:src|href)="([^"]+)"/g)].map((m) => m[1]);
    for (const [, set] of text.matchAll(/\bsrcset="([^"]+)"/g)) named.push(...set.split(",").map((s) => s.trim().split(" ")[0]));
    ok(named.length >= 3, page);
    for (const path of named) {
      ok(!/^[a-z][a-z0-9+.-]*:|^\/\//i.test(path), `${page} reaches out to ${path}`);
      readFile(`../${path}`, "binary");
    }
    ok(!/<style|\sstyle=|\son[a-z]+=|<script(?![^>]*\ssrc=)/i.test(text), `${page} has inline style or script`);
  }
  ok(!/url\(|@import|@font-face/.test(file("ui.css")), "the stylesheet loads nothing");
});

test("every switch is a real, labelled checkbox", () => {
  for (const page of PAGES) {
    const text = file(page);
    for (const [input] of text.matchAll(/<input type="checkbox"[^>]*>/g)) {
      const id = /\bid="([^"]+)"/.exec(input)?.[1];
      ok(id && /role="switch"/.test(input) && /class="switch"/.test(input), `${page}: ${input}`);
      ok(text.includes(`for="${id}"`), `${page}: ${id} has no label`);
    }
    for (const [, id] of text.matchAll(/aria-(?:describedby|labelledby)="([^"]+)"/g)) {
      ok(text.includes(`id="${id}"`), `${page} lacks ${id}`);
    }
  }
  for (const key of ["enabled", "interceptDownloads", "interceptClicks", "detectMedia", "detectForms", "sendCookies", "showPageNote"]) {
    ok(file("options.html").includes(`id="${key}"`) && file("options.js").includes(`"${key}"`), key);
  }
  for (const id of ["connection", "result"]) {
    ok(new RegExp(`id="${id}"[^>]*role="status"`).test(file("popup.html") + file("options.html")), id);
  }
});

test("the content script loads the files the background registers, and nothing asks for more", () => {
  const core = file("lib/background-core.js");
  ok(core.includes('const SCRIPT_FILES = ["lib/match.js", "lib/toast.js", "content.js"];'));
  for (const path of ["lib/match.js", "lib/toast.js", "content.js"]) ok(!/^\s*(?:import|export)\b/m.test(file(path)), `${path} must be a classic script`);
  equal(manifest.version, "1.2.0");
});

test("every page id used by a script exists", () => {
  for (const [script, page] of [["popup.js", "popup.html"], ["options.js", "options.html"]]) {
    for (const [, id] of file(script).matchAll(/byId\("([^"]+)"\)/g)) {
      ok(file(page).includes(`id="${id}"`), `${page} lacks ${id}`);
    }
  }
});
