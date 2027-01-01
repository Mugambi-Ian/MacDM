// Link interception and media scan. Registered only when the owner turned one of them on.
// lib/match.js and lib/toast.js are loaded before this file.
(() => {
  if (globalThis.macdmContentLoaded) return;
  globalThis.macdmContentLoaded = true;

  const M = globalThis.MacDMMatch;
  const api = globalThis.browser ?? globalThis.chrome;
  let state = { intercept: false, scanMedia: false, bypassKey: "alt" };
  let askedAt = 0;
  let replaying = false;
  const reported = new Set();

  async function ask(message) {
    try {
      return await api.runtime.sendMessage(message);
    } catch {
      return undefined; // The extension was reloaded or removed.
    }
  }

  // Keeps the ping behind the snapshot younger than 5 s by the time a click arrives.
  async function refresh(minimumAge) {
    if (Date.now() - askedAt < minimumAge) return;
    askedAt = Date.now();
    state = (await ask({ type: "snapshot" })) ?? state;
  }

  const anchorOf = (event) =>
    event.composedPath().find((node) => node.tagName === "A" && node.hasAttribute?.("href"));

  // The browser does what it would have done, after a failed hand-off.
  function replay(anchor) {
    const target = anchor.getAttribute("target");
    // A new window opened this long after the click would be blocked.
    anchor.setAttribute("target", "_self");
    replaying = true;
    try {
      if (anchor.isConnected) anchor.click();
      else location.assign(anchor.href);
    } finally {
      replaying = false;
      if (target === null) anchor.removeAttribute("target");
      else anchor.setAttribute("target", target);
    }
  }

  function onClick(event) {
    // Clicks made up by page scripts must not add downloads.
    if (replaying || !event.isTrusted) return;
    const anchor = anchorOf(event);
    if (M.bypassHeld(event, state.bypassKey)) {
      ask({ type: "bypass", url: anchor ? String(anchor.href) : "" });
      return;
    }
    if (!anchor || event.button !== 0 || event.defaultPrevented) return;
    if (event.metaKey || event.ctrlKey || event.shiftKey || event.altKey) return;
    const url = String(anchor.href);
    if (!state.intercept || Date.now() - state.pingAt >= 5000 || !M.isWebURL(url)) return;
    const name = anchor.getAttribute("download") || M.fileNameFromURL(url);
    if (!M.matchesCapture(M.fileNameFromURL(url), state.extensions)
      && !M.matchesCapture(name, state.extensions)) return;
    if (!M.siteAllowed(location.href, url, state)) return;
    event.preventDefault();
    ask({ type: "handoff", url }).then((result) => {
      if (!result?.ok) replay(anchor);
    });
  }

  function scan() {
    if (!state.scanMedia || document.visibilityState !== "visible") return;
    const found = [];
    for (const element of document.querySelectorAll("video, audio source, video source")) {
      found.push(element.currentSrc || element.src);
    }
    for (const entry of performance.getEntriesByType("resource")) found.push(entry.name);
    const urls = found.filter((url) => url && !reported.has(url) && M.mediaKindFromURL(url)).slice(0, 20);
    if (!urls.length) return;
    urls.forEach((url) => reported.add(url));
    ask({ type: "media", urls });
  }

  // The background asks the page itself, not the frames in it, to say that a download went to MacDM.
  api.runtime.onMessage?.addListener((message, sender, reply) => {
    if (sender?.id !== api.runtime.id || message?.type !== "note" || window.top !== window) return false;
    reply(globalThis.MacDMNote?.(message.note) === true);
    return false;
  });

  addEventListener("click", onClick, true);
  addEventListener("contextmenu", (event) => {
    if (event.isTrusted) ask({ type: "optionContextMenu", held: event.altKey });
  }, true);
  const nearLink = (event) => {
    if (anchorOf(event)) refresh(3000);
  };
  addEventListener("pointerover", nearLink, true);
  addEventListener("pointerdown", nearLink, true);
  addEventListener("focusin", nearLink, true);
  addEventListener("keydown", (event) => {
    if (event.key === "Enter") nearLink(event);
  }, true);
  document.addEventListener("visibilitychange", () => {
    if (document.visibilityState === "visible") refresh(3000);
  });

  refresh(0).then(() => {
    if (state.scanMedia) setInterval(scan, 3000);
  });
})();
