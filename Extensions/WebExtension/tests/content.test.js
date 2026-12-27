// content.js against a mocked page: what it takes over and what it leaves to the browser.
import { equal, flush, ok, test } from "./harness.js";

const sent = [];
const listeners = {};
let handoff = { ok: true };
const snapshot = {
  intercept: true, scanMedia: false, bypassKey: "alt", pingAt: Date.now() + 60000,
  extensions: ["zip"], disabled: [], blocked: [], allowed: [],
};

globalThis.chrome = {
  runtime: {
    sendMessage: async (message) => {
      sent.push(message);
      return message.type === "snapshot" ? snapshot : message.type === "handoff" ? handoff : undefined;
    },
  },
};
globalThis.location = { href: "https://page.test/", assign() {} };
globalThis.document = { addEventListener() {}, visibilityState: "visible" };
globalThis.addEventListener = (type, listener) => { listeners[type] = listener; };
load("../content.js");

function anchor(href, attributes = {}) {
  const all = { href, ...attributes };
  return {
    tagName: "A",
    href,
    isConnected: true,
    replayed: [],
    hasAttribute: (name) => name in all,
    getAttribute: (name) => all[name] ?? null,
    setAttribute: (name, value) => { all[name] = value; },
    removeAttribute: (name) => { delete all[name]; },
    click() { this.replayed.push(all.target); },
  };
}

async function click(target, extra = {}) {
  await flush();
  sent.length = 0;
  let prevented = false;
  listeners.click({
    isTrusted: true, button: 0, composedPath: () => [target],
    preventDefault: () => { prevented = true; }, ...extra,
  });
  await flush();
  return prevented;
}

test("content: a matching link is handed over", async () => {
  ok(await click(anchor("https://h.test/a.zip")));
  equal(sent, [{ type: "handoff", url: "https://h.test/a.zip" }]);
});

test("content: bypass key, other links and synthetic clicks are left alone", async () => {
  ok(!(await click(anchor("https://h.test/a.zip"), { altKey: true })));
  equal(sent, [{ type: "bypass", url: "https://h.test/a.zip" }]);
  for (const [href, extra] of [
    ["https://h.test/a.html", {}],
    ["https://h.test/a.zip", { metaKey: true }],
    ["https://h.test/a.zip", { button: 1 }],
    ["https://h.test/a.zip", { isTrusted: false }],
    ["blob:https://h.test/a.zip", {}],
  ]) {
    ok(!(await click(anchor(href), extra)), href);
    equal(sent, []);
  }
});

test("content: a failed hand-off is replayed for the browser", async () => {
  handoff = { ok: false };
  const link = anchor("https://h.test/a.zip", { target: "_blank" });
  ok(await click(link));
  equal(link.replayed, ["_self"]);
  equal(link.getAttribute("target"), "_blank");
  handoff = { ok: true };
});
