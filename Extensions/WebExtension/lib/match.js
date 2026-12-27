// URL, host and file-type matching. A classic script, so that the content script can load it as
// well; modules import it for its side effect and read globalThis.MacDMMatch.
globalThis.MacDMMatch = (() => {
  const WEB = ["http:", "https:"];
  const VIDEO_EXTENSIONS = ["mp4", "m4v", "webm", "mov", "mkv"];

  function parseURL(text) {
    try {
      return new URL(text);
    } catch {
      return null;
    }
  }

  const isWebURL = (text) => WEB.includes(parseURL(text)?.protocol);
  const hostOf = (text) => (parseURL(text)?.hostname ?? "").toLowerCase().replace(/\.$/, "");

  // Accepts "example.com", "*.example.com" or a pasted URL.
  function normalizeHost(entry) {
    let host = String(entry).trim().toLowerCase();
    host = host.replace(/^[a-z][a-z0-9+.-]*:\/\//, "").split(/[/?#]/)[0];
    host = host.replace(/^.*@/, "").replace(/^\*\./, "");
    host = host.startsWith("[") ? host.slice(0, host.indexOf("]") + 1) : host.split(":")[0];
    return host.replace(/\.$/, "");
  }

  // A listed host covers its subdomains.
  function hostListed(host, list) {
    if (!host) return false;
    return (list ?? []).some((entry) => {
      const listed = normalizeHost(entry);
      return listed !== "" && (host === listed || host.endsWith("." + listed));
    });
  }

  // Site rules of spec/07 section 4.3, step 4.
  function siteAllowed(pageURL, downloadURL, { disabled, blocked, allowed }) {
    const hosts = [hostOf(pageURL), hostOf(downloadURL)].filter(Boolean);
    if (hosts.some((h) => hostListed(h, disabled) || hostListed(h, blocked))) return false;
    return !allowed?.length || hosts.some((h) => hostListed(h, allowed));
  }

  const baseName = (path) => String(path ?? "").split(/[/\\]/).pop();

  function fileNameFromURL(text) {
    const last = baseName(parseURL(text)?.pathname);
    try {
      return baseName(decodeURIComponent(last));
    } catch {
      return last;
    }
  }

  function cut(name) {
    const dot = name.lastIndexOf(".");
    if (dot <= 0 || dot === name.length - 1) return null;
    return { stem: name.slice(0, dot), ext: name.slice(dot + 1).toLowerCase() };
  }

  const extensionOf = (name) => cut(name)?.ext ?? "";

  // The archive type of a volume name, following ArchiveSet.identify in the app.
  function archiveSetType(name) {
    const parts = cut(name);
    if (!parts) return null;
    const { stem, ext } = parts;
    if (ext === "rar" || ext === "zip") return ext;
    if (/^r[0-9]{2,3}$/.test(ext)) return "rar";
    if (/^z[0-9]{2}$/.test(ext)) return "zip";
    if (/^[0-9]{3}$/.test(ext)) {
      const inner = cut(stem)?.ext;
      return inner === "7z" || inner === "zip" ? inner : null;
    }
    return null;
  }

  function matchesCapture(name, extensions) {
    const listed = new Set((extensions ?? []).map((e) => String(e).toLowerCase().replace(/^\./, "")));
    const ext = extensionOf(name);
    if (ext && listed.has(ext)) return true;
    const type = archiveSetType(name);
    return type !== null && listed.has(type);
  }

  const bypassHeld = (event, key) =>
    Boolean(key === "shift" ? event.shiftKey : key === "meta" ? event.metaKey : event.altKey);

  // For media found without response headers.
  function mediaKindFromURL(text) {
    if (!isWebURL(text)) return null;
    const ext = extensionOf(fileNameFromURL(text));
    if (ext === "m3u8") return "hls";
    if (ext === "mpd") return "dash";
    return VIDEO_EXTENSIONS.includes(ext) ? "video" : null;
  }

  return {
    parseURL, isWebURL, hostOf, normalizeHost, hostListed, siteAllowed, baseName, fileNameFromURL,
    extensionOf, archiveSetType, matchesCapture, bypassHeld, mediaKindFromURL,
  };
})();
