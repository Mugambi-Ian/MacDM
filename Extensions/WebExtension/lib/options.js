// The options of spec/07 section 4.2, plus `detectMedia` and `detectForms`.
import "./match.js";

const M = globalThis.MacDMMatch;
export const DEFAULT_PORT = 47611;
export const BYPASS_KEYS = ["alt", "shift", "meta"];
export const OPTION_KEYS = [
  "token", "port", "enabled", "interceptDownloads", "interceptClicks", "sendCookies",
  "detectMedia", "detectForms", "showPageNote", "bypassKey", "disabledSites",
];

export const isToken = (text) => /^[A-Za-z0-9_-]{16,256}$/.test(text);

export function validPort(value) {
  const port = Number(value);
  return Number.isInteger(port) && port >= 1 && port <= 65535 ? port : DEFAULT_PORT;
}

export function readOptions(stored, platform) {
  const flag = (key, fallback) => (typeof stored?.[key] === "boolean" ? stored[key] : fallback);
  const token = typeof stored?.token === "string" && isToken(stored.token) ? stored.token : "";
  const sites = Array.isArray(stored?.disabledSites) ? stored.disabledSites : [];
  return {
    token,
    port: validPort(stored?.port ?? DEFAULT_PORT),
    enabled: flag("enabled", true),
    interceptDownloads: flag("interceptDownloads", true),
    interceptClicks: flag("interceptClicks", platform.interceptClicksByDefault),
    sendCookies: flag("sendCookies", false),
    detectMedia: platform.mediaDetection === true && flag("detectMedia", false),
    detectForms: flag("detectForms", false),
    showPageNote: flag("showPageNote", true),
    bypassKey: BYPASS_KEYS.includes(stored?.bypassKey) ? stored.bypassKey : "alt",
    disabledSites: sites.map((s) => M.normalizeHost(s)).filter(Boolean).slice(0, 500),
  };
}
