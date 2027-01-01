// lib/toast.js against a mocked page: what it builds, and that it stands on its own.
import { equal, ok, test } from "./harness.js";
import "../lib/toast.js";

// Scoped to this file's tests: other tests have their own idea of a page.
function withPage(run, { framed = false, styles = true } = {}) {
  const names = ["window", "document", "CSSStyleSheet", "setTimeout"];
  const before = names.map((name) => [name, Object.getOwnPropertyDescriptor(globalThis, name)]);
  const timers = [];
  const made = [];
  const node = (tag) => {
    const self = {
      tag, children: [], attributes: {}, classes: new Set(), parent: null, textContent: "",
      set className(value) { self.classes = new Set(value.split(" ")); },
      classList: { add: (name) => self.classes.add(name) },
      setAttribute(name, value) { self.attributes[name] = value; },
      append(...nodes) {
        for (const child of nodes) {
          child.parent = self;
          self.children.push(child);
        }
      },
      remove() {
        if (self.parent) self.parent.children = self.parent.children.filter((child) => child !== self);
        self.parent = null;
      },
      attachShadow(init) {
        self.shadow = { ...node("#shadow"), mode: init.mode, adoptedStyleSheets: [] };
        return self.shadow;
      },
    };
    made.push(self);
    return self;
  };
  const root = node("html");
  const page = {
    root,
    timers,
    made,
    notes: () => root.children.filter((child) => child.tag === "macdm-note"),
    texts: (host) => host.shadow.children[0].children[1].children.map((line) => line.textContent),
  };
  globalThis.window = { top: framed ? {} : null };
  if (!framed) globalThis.window.top = globalThis.window;
  globalThis.document = {
    documentElement: root,
    createElement: node,
    querySelectorAll: (tag) => root.children.filter((child) => child.tag === tag),
  };
  globalThis.CSSStyleSheet = class {
    constructor() {
      if (!styles) throw new TypeError("Illegal constructor");
    }
    replaceSync(text) { this.text = text; }
  };
  globalThis.setTimeout = (run, ms) => timers.push({ run, ms });
  try {
    return run(page);
  } finally {
    for (const [name, descriptor] of before) {
      if (descriptor) Object.defineProperty(globalThis, name, descriptor);
      else delete globalThis[name];
    }
  }
}

const note = { title: "Downloading", detail: "a.zip", tone: "sent" };

test("toast: a closed shadow root, a constructed stylesheet, text only", () => {
  withPage((page) => {
    equal(globalThis.MacDMNote(note), true);
    const [host] = page.notes();
    equal([page.notes().length, host.parent === page.root, host.shadow.mode], [1, true, "closed"]);
    const [sheet] = host.shadow.adoptedStyleSheets;
    for (const needed of [":host", "pointer-events: none", "backdrop-filter", "border-radius: 14px",
      "prefers-color-scheme: dark", "prefers-reduced-motion: reduce"]) {
      ok(sheet.text.includes(needed), needed);
    }
    const [card] = host.shadow.children;
    equal([card.attributes.role, card.attributes["aria-live"], [...card.classes]], ["status", "polite", ["card", "sent"]]);
    equal(page.texts(host), ["Downloading", "a.zip"]);
    ok(page.made.every((made) => !["style", "link", "script"].includes(made.tag) && !("style" in made.attributes)));
  });
});

test("toast: stays about 3.5 s, fades and goes; a new one replaces the old", () => {
  withPage((page) => {
    globalThis.MacDMNote(note);
    globalThis.MacDMNote({ title: "MacDM is asking you", detail: "<b>12 links</b>", tone: "asked" });
    const [host] = page.notes();
    equal(page.notes().length, 1);
    equal(page.texts(host), ["MacDM is asking you", "<b>12 links</b>"]);
    ok(host.shadow.children[0].classes.has("asked"));
    const stay = page.timers.pop();
    equal(stay.ms, 3500);
    stay.run();
    ok(host.shadow.children[0].classes.has("leaving"));
    page.timers.pop().run();
    equal(page.notes().length, 0);
    // The timers of the one that was replaced find it gone already.
    page.timers.forEach((timer) => timer.run());
  });
});

test("toast: not in a frame, and nothing is left behind where the page cannot show it", () => {
  withPage((page) => {
    equal([globalThis.MacDMNote(note), page.made.length], [false, 1]);
  }, { framed: true });
  withPage((page) => {
    equal([globalThis.MacDMNote(note), page.notes().length, page.timers.length], [false, 0, 0]);
  }, { styles: false });
  withPage((page) => {
    equal(globalThis.MacDMNote({ title: "Downloading" }), true);
    equal(page.texts(page.notes()[0]), ["Downloading"]);
    equal(globalThis.MacDMNote(undefined), true);
  });
});

test("toast: the function runs on its own, as the browser runs it in a page", () => {
  // scripting.executeScript sends the function's text. Evaluated here outside every module, it
  // sees only what a page has.
  const text = globalThis.MacDMNote.toString();
  const alone = (0, eval)(`(${text})`);
  withPage((page) => {
    equal(alone(note), true);
    equal(page.texts(page.notes()[0]), ["Downloading", "a.zip"]);
  });
  ok(!/\bapi\b|chrome\.|browser\.|globalThis|innerHTML|setAttribute\("style"/.test(text));
});
