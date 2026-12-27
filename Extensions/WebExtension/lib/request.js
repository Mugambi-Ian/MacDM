// Builds the bodies of POST /v1/jobs within the limits of spec/07 section 2.1.
import "./match.js";

const M = globalThis.MacDMMatch;
export const LIMITS = { jobs: 200, body: 256 * 1024, string: 8 * 1024, cookies: 16 * 1024 };
export const CONFIRM_ABOVE = 10;

export function byteLength(text) {
  let bytes = 0;
  for (const char of text) {
    const code = char.codePointAt(0);
    bytes += code < 0x80 ? 1 : code < 0x800 ? 2 : code < 0x10000 ? 3 : 4;
  }
  return bytes;
}

const fits = (text, limit = LIMITS.string) =>
  typeof text === "string" && text !== "" && byteLength(text) <= limit;

export const joinCookies = (cookies) =>
  (cookies ?? []).map((c) => (c.name ? `${c.name}=${c.value}` : c.value)).join("; ");

// Magnet links are torrents; anything else must be http or https. Returns null for the rest.
export function kindForURL(url) {
  const protocol = M.parseURL(url)?.protocol;
  if (protocol === "magnet:") return "torrent";
  return protocol === "http:" || protocol === "https:" ? "http" : null;
}

// Returns null when the URL cannot be sent. Optional fields that are too long are left out.
export function buildJob(input) {
  const { url, finalUrl, filename, referrer, mime, size, userAgent, cookies } = input;
  const kind = input.kind ?? kindForURL(url);
  if (!kind || !fits(url)) return null;
  if (kind === "torrent" ? kindForURL(url) !== "torrent" : kindForURL(url) !== "http") return null;
  const job = { url, kind };
  if (M.isWebURL(finalUrl) && fits(finalUrl)) job.finalUrl = finalUrl;
  if (fits(filename)) job.filename = filename;
  if (M.isWebURL(referrer) && fits(referrer)) job.referrer = referrer;
  if (fits(mime)) job.mime = mime;
  if (Number.isSafeInteger(size) && size > 0) job.size = size;
  if (fits(userAgent)) job.userAgent = userAgent;
  if (kind !== "torrent" && fits(cookies, LIMITS.cookies)) job.cookies = cookies;
  return job;
}

// Takes as many jobs as one request may hold; `omitted` counts the others.
// `request` is the id by which the app can be asked to drop these jobs again.
export function buildRequest(jobs, { confirm = false, browser, request }) {
  const body = { jobs: [], confirm: confirm || jobs.length > CONFIRM_ABOVE, browser };
  if (request) body.request = request;
  let bytes = byteLength(JSON.stringify(body));
  for (const job of jobs) {
    const added = byteLength(JSON.stringify(job)) + 1;
    if (body.jobs.length >= LIMITS.jobs || bytes + added > LIMITS.body) break;
    body.jobs.push(job);
    bytes += added;
  }
  return { body, omitted: jobs.length - body.jobs.length };
}

// Every http(s) URL written in the text, then every link inside the selection.
export function selectionURLs(text, hrefs) {
  const written = (String(text ?? "").match(/https?:\/\/[^\s<>"'`]+/gi) ?? [])
    .map((url) => url.replace(/[.,;:!?)\]}]+$/, ""));
  return [...new Set([...written, ...(hrefs ?? [])])].filter((url) => M.isWebURL(url));
}
