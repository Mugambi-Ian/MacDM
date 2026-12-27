// Media detection (spec/07 section 4.6).
import "./match.js";

const M = globalThis.MacDMMatch;
// Playlists stay hidden until the app can download them (M3).
export const SHOW_PLAYLISTS = false;
export const MAX_PER_TAB = 20;
const MINIMUM_VIDEO = 1024 * 1024;

const HLS_TYPES = ["application/vnd.apple.mpegurl", "application/x-mpegurl"];
// Pieces of a stream are not downloads of their own.
const SEGMENT_TYPES = ["video/mp2t", "video/iso.segment"];
const SEGMENT_EXTENSIONS = ["ts", "m4s"];

function header(headers, name) {
  return headers?.find((h) => h.name.toLowerCase() === name)?.value ?? "";
}

// Returns "hls", "dash", "video" or null for one response.
export function classifyResponse(url, headers) {
  if (!M.isWebURL(url)) return null;
  const ext = M.extensionOf(M.fileNameFromURL(url));
  const type = header(headers, "content-type").split(";")[0].trim().toLowerCase();
  if (ext === "m3u8" || HLS_TYPES.includes(type)) return "hls";
  if (ext === "mpd" || type === "application/dash+xml") return "dash";
  if (!type.startsWith("video/") || SEGMENT_TYPES.includes(type) || SEGMENT_EXTENSIONS.includes(ext)) {
    return null;
  }
  // A range reply states the whole length after the slash.
  const total = header(headers, "content-range").split("/")[1] ?? header(headers, "content-length");
  return Number(total) > MINIMUM_VIDEO ? "video" : null;
}

// Keeps the latest MAX_PER_TAB, one per URL.
export function addMedia(list, item) {
  if (list.some((known) => known.url === item.url)) return list;
  return [...list, item].slice(-MAX_PER_TAB);
}

export const visibleMedia = (list, showPlaylists = SHOW_PLAYLISTS) =>
  list.filter((item) => showPlaylists || item.kind === "video");

export const jobKind = (mediaKind) => (mediaKind === "video" ? "http" : mediaKind);
