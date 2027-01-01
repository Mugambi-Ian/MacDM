// The note a page shows when a download went to MacDM (spec/07 section 4.10). A classic script:
// the content script loads it, and the service worker hands the same function to
// scripting.executeScript. It therefore uses nothing outside itself, and nothing a page's
// Content-Security-Policy could refuse: no style element, no style attribute, no markup.
globalThis.MacDMNote = function showNote(note) {
  const TAG = "macdm-note";
  const STAY = 3500;
  const LEAVE = 250;
  const CSS = `
    :host {
      all: initial !important;
      position: fixed !important;
      top: 16px !important;
      right: 16px !important;
      z-index: 2147483647 !important;
      display: block !important;
      pointer-events: none !important;
    }
    .card {
      display: flex;
      align-items: center;
      gap: 12px;
      box-sizing: border-box;
      min-width: 220px;
      max-width: min(360px, calc(100vw - 32px));
      padding: 12px 18px 12px 12px;
      border-radius: 14px;
      background: rgba(255, 255, 255, .88);
      -webkit-backdrop-filter: saturate(180%) blur(20px);
      backdrop-filter: saturate(180%) blur(20px);
      box-shadow: 0 0 0 .5px rgba(0, 0, 0, .14), 0 12px 32px rgba(0, 0, 0, .18), 0 2px 6px rgba(0, 0, 0, .08);
      color: #1d1d1f;
      font: 13px/1.35 -apple-system, BlinkMacSystemFont, "SF Pro Text", "Helvetica Neue", sans-serif;
      -webkit-font-smoothing: antialiased;
      direction: ltr;
      text-align: left;
      user-select: none;
      pointer-events: none;
      animation: arrive .22s cubic-bezier(.2, .8, .2, 1) both;
    }
    .card.leaving { animation: leave .25s ease both; }
    .mark {
      flex: none;
      position: relative;
      width: 26px;
      height: 26px;
      border-radius: 50%;
      background: #34c759;
    }
    .sent .mark::after {
      content: "";
      position: absolute;
      left: 9.5px;
      top: 5.5px;
      width: 5px;
      height: 10px;
      border: solid #fff;
      border-width: 0 2.25px 2.25px 0;
      transform: rotate(45deg);
    }
    .asked .mark { background: #ff9f0a; }
    .asked .mark::after {
      content: "?";
      position: absolute;
      inset: 0;
      color: #1d1d1f;
      font-size: 16px;
      font-weight: 700;
      line-height: 26px;
      text-align: center;
    }
    .text { min-width: 0; }
    .title, .detail { overflow: hidden; text-overflow: ellipsis; white-space: nowrap; }
    .title { font-weight: 600; letter-spacing: -.01em; }
    .detail { color: #515154; }
    @keyframes arrive {
      from { opacity: 0; transform: translateY(-10px) scale(.96); }
    }
    @keyframes leave {
      to { opacity: 0; transform: translateY(-6px) scale(.98); }
    }
    @media (prefers-color-scheme: dark) {
      .card {
        background: rgba(44, 44, 46, .86);
        box-shadow: 0 0 0 .5px rgba(255, 255, 255, .2), 0 12px 32px rgba(0, 0, 0, .5), 0 2px 6px rgba(0, 0, 0, .3);
        color: #f5f5f7;
      }
      .mark { background: #30d158; }
      .detail { color: #d1d1d6; }
    }
    @media (prefers-reduced-motion: reduce) {
      .card, .card.leaving { animation: none; }
      .card.leaving { opacity: 0; }
    }
  `;
  try {
    // Only the page itself says it, not every frame in it.
    if (window.top !== window) return false;
    for (const old of document.querySelectorAll(TAG)) old.remove();
    const host = document.createElement(TAG);
    const root = host.attachShadow({ mode: "closed" });
    const sheet = new CSSStyleSheet();
    sheet.replaceSync(CSS);
    root.adoptedStyleSheets = [sheet];
    const make = (className, parent) => {
      const node = document.createElement("div");
      node.className = className;
      parent.append(node);
      return node;
    };
    const card = make(`card ${note?.tone === "asked" ? "asked" : "sent"}`, root);
    card.setAttribute("role", "status");
    card.setAttribute("aria-live", "polite");
    make("mark", card).setAttribute("aria-hidden", "true");
    const text = make("text", card);
    const title = make("title", text);
    const detail = note?.detail ? make("detail", text) : null;
    document.documentElement.append(host);
    // Filled once it is in the page, so that a screen reader says it. Page strings are text only.
    title.textContent = String(note?.title ?? "");
    if (detail) detail.textContent = String(note.detail);
    setTimeout(() => {
      card.classList.add("leaving");
      setTimeout(() => host.remove(), LEAVE);
    }, STAY);
    return true;
  } catch {
    // The page is not one that can show it; the badge and the popup still say it.
    return false;
  }
};
