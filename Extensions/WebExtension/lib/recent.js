// What the owner is told about a hand-off (spec/07 sections 4.7, 4.9 and 4.10): the popup's
// "Downloads" rows, the count on the badge and the note on the page. A row holds a name,
// a time, an outcome and MacDM's id of the download: never an address.
import "./match.js";

const M = globalThis.MacDMMatch;
export const RECENT_KEPT = 5;
// How long the newest row stands out in the popup.
export const FRESH = 10000;
const NAME_LENGTH = 200;

export const TITLES = {
  sent: "Downloading",
  asked: "MacDM is asking you",
  partial: "Some links were not sent",
  failed: "Not sent to MacDM",
};
// The same, as the status of a row.
export const STATUS = {
  sent: "Sent",
  asked: "MacDM is asking you",
  partial: "Some were not sent",
  failed: "Not sent",
};
// By the status of the job in the app, while it is on the app's list of active downloads.
const ACTIVITY = { queued: "Waiting", waiting: "Waiting", paused: "Paused", processing: "Finishing" };

// `result` is what a send returned. "asked": MacDM has it and puts a question to the owner first.
export function outcomeOf({ ok, taken, omitted }) {
  if (!ok) return "failed";
  if (omitted) return "partial";
  return taken ? "sent" : "asked";
}

export const isJobId = (text) =>
  typeof text === "string" && /^[0-9a-f]{8}(-[0-9a-f]{4}){3}-[0-9a-f]{12}$/i.test(text);

// MacDM's id of the download, when one job was sent and the answer names exactly one.
export function jobIdOf(sent, json) {
  const list = (value) => (Array.isArray(value) ? value : []);
  const ids = [...list(json?.ids), ...list(json?.duplicates)];
  return sent === 1 && ids.length === 1 && isJobId(ids[0]) ? ids[0] : undefined;
}

// Opens the app with that download selected, or just the app (spec/07 section 7.1).
export const showLink = (id) => (isJobId(id) ? `macdm://show?id=${id}` : "macdm://show");

function magnetName(url) {
  if (M.parseURL(url)?.protocol !== "magnet:") return "";
  const name = /[?&]dn=([^&#]*)/.exec(url)?.[1] ?? "";
  try {
    return decodeURIComponent(name.replace(/\+/g, " ")) || "Magnet link";
  } catch {
    return "Magnet link";
  }
}

// One request is one row: a file by its name, several links by their number.
export function describe(inputs) {
  const [first] = inputs;
  if (inputs.length !== 1) {
    return { name: `${inputs.length} links` };
  }
  const name = M.baseName(first.filename) || M.fileNameFromURL(first.url) || magnetName(first.url)
    || M.hostOf(first.url) || "Download";
  return { name: name.slice(0, NAME_LENGTH) };
}

export function entryFor(inputs, result, at) {
  const entry = { ...describe(inputs), at, outcome: outcomeOf(result) };
  if (inputs.length > 1) entry.count = inputs.length;
  if (entry.outcome === "sent" && isJobId(result.id)) entry.id = result.id;
  return entry;
}

// Newest first.
export const addEntry = (list, entry) => [entry, ...list].slice(0, RECENT_KEPT);

// What was stored, without anything that is not a row.
export function readRecent(stored) {
  return (Array.isArray(stored) ? stored : [])
    .filter((e) => typeof e?.name === "string" && Number.isFinite(e.at) && Object.hasOwn(TITLES, e.outcome))
    .map(({ name, at, outcome, count, id }) => {
      const entry = { name: name.slice(0, NAME_LENGTH), at, outcome };
      if (Number.isSafeInteger(count) && count > 1) entry.count = count;
      if (isJobId(id)) entry.id = id;
      return entry;
    })
    .slice(0, RECENT_KEPT);
}

// `sent`: downloads handed over since the browser was opened. `unseen`: those of them the owner
// has not looked at yet.
export function readCounts(stored) {
  const number = (value) => (Number.isSafeInteger(value) && value > 0 ? value : 0);
  return { sent: number(stored?.sent), unseen: number(stored?.unseen) };
}

export const badgeCount = (count) => (count > 99 ? "99+" : count > 0 ? String(count) : "");

// Rows whose download is on the app's list of active ones get its progress.
export function withProgress(entries, jobs) {
  const active = new Map((Array.isArray(jobs) ? jobs : [])
    .filter((job) => typeof job?.id === "string")
    .map((job) => [job.id.toLowerCase(), job]));
  return entries.map((entry) => {
    const job = entry.id && active.get(entry.id.toLowerCase());
    if (!job) return entry;
    const known = typeof job.fraction === "number" && Number.isFinite(job.fraction);
    return {
      ...entry,
      activity: ACTIVITY[job.status] ?? "Downloading",
      fraction: known ? Math.min(1, Math.max(0, job.fraction)) : null,
    };
  });
}

export const isFresh = (entry, now) => Math.abs(now - entry.at) < FRESH;

export function relativeTime(at, now) {
  const minutes = Math.floor((now - at) / 60000);
  if (minutes < 1) return "just now";
  if (minutes < 60) return `${minutes} min ago`;
  const hours = Math.floor(minutes / 60);
  if (hours < 24) return `${hours} hr ago`;
  const days = Math.floor(hours / 24);
  return days === 1 ? "yesterday" : `${days} days ago`;
}

// The note for the page. Null when nothing went to MacDM: then the badge and the popup say it.
export function noteFor(entry) {
  if (entry.outcome !== "sent" && entry.outcome !== "asked") return null;
  return { title: TITLES[entry.outcome], detail: entry.name, tone: entry.outcome };
}
