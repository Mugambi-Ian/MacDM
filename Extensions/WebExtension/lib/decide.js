// The take-over decision of spec/07 section 4.3. The first "no" leaves the download to the browser.
// Step 7, the ping, needs the network and is made by the caller after these.
import "./match.js";

const M = globalThis.MacDMMatch;
const no = (reason) => ({ take: false, reason });
const yes = { take: true, reason: "" };

export const downloadName = (item) =>
  M.baseName(item.filename) || M.fileNameFromURL(item.finalUrl || item.url);

export function knownSize(item) {
  for (const value of [item.fileSize, item.totalBytes]) {
    if (Number.isSafeInteger(value) && value > 0) return value;
  }
  return null;
}

// Steps 1 to 3: nothing has to be asked of the app.
export function decideLocal(item, options, bypassed) {
  if (!options.enabled) return no("disabled");
  if (!options.token) return no("unpaired");
  if (!options.interceptDownloads) return no("intercept-off");
  if (bypassed) return no("bypass-key");
  if (!M.isWebURL(item.url) || !M.isWebURL(item.finalUrl || item.url)) return no("scheme");
  return yes;
}

// Steps 4 to 6: need the app's capture settings.
export function decideWithSettings(item, options, settings) {
  const url = item.finalUrl || item.url;
  const rules = {
    disabled: options.disabledSites,
    blocked: settings.captureBlockedSites,
    allowed: settings.captureAllowedSites,
  };
  if (!M.siteAllowed(item.referrer, url, rules)) return no("site");
  const name = downloadName(item);
  const named = M.extensionOf(name) ? name : M.fileNameFromURL(url);
  if (!M.matchesCapture(named, settings.captureExtensions)) return no("file-type");
  const size = knownSize(item);
  if (size !== null && size < settings.captureMinimumSize) return no("size");
  return yes;
}
