# 10 — RSS Feeds

Module: `MacDMFeeds`. Milestone: M3. Builder: Sonnet.

MacDM checks feeds the owner adds and downloads the files they link to (podcast episodes, release files, videos). `http` and `https` enclosures become ordinary downloads; torrent files and magnet links become torrent jobs (spec/13).

---

## 1. Model

```swift
public struct Feed: Codable, Sendable, Equatable, Identifiable {
    public var id: UUID
    public var url: URL
    public var title: String                 // from the feed; editable
    public var enabled: Bool
    public var intervalMinutes: Int          // default 30; allowed 5...1440
    public var autoDownload: Bool            // false: items are listed, the owner picks
    public var include: [String]             // case-insensitive substrings or /regex/; empty = all
    public var exclude: [String]
    public var minimumSize: Int64?           // from enclosure length when present
    public var maximumSize: Int64?
    public var destinationDirectory: String? // nil: default download folder
    public var subfolderPerFeed: Bool        // default true: <dest>/<feed title>/
    public var category: Category?           // nil: automatic
    public var startPaused: Bool
    public var keepLatest: Int?              // only auto-download the newest N per refresh
    public var etag: String?
    public var lastModified: String?
    public var lastChecked: Date?
    public var lastError: String?
}

public struct FeedItem: Codable, Sendable, Equatable, Identifiable {
    public var id: String                    // guid, else enclosure URL, else link
    public var feedID: UUID
    public var title: String
    public var published: Date?
    public var enclosures: [Enclosure]       // url, length, type
    public var state: ItemState              // .new, .seen, .queued(jobID), .skipped(reason)
}
```

Feeds live in `Settings.feeds`. Items live in `feeds/<feedID>.json` (latest 2,000 per feed; older ones are dropped, but their ids stay in a compact `seen` set capped at 10,000 so they are not downloaded again).

---

## 2. Fetching

1. Scheduler: one timer for the earliest due feed. Feeds are checked sequentially, never more than 2 at once. Checks are skipped while the network is unsatisfied or constrained (per spec/04 section 6) and are not subject to download schedule windows (fetching a small feed is always allowed; resulting jobs obey schedules).
2. Request: `GET` with `If-None-Match` and `If-Modified-Since` when stored, `Accept: application/rss+xml, application/atom+xml, application/xml;q=0.9, */*;q=0.5`, the default User-Agent, 20 s timeout, maximum body 10 MiB, redirects followed (a permanent redirect updates `feed.url`).
3. `304`: update `lastChecked` only.
4. Errors: stored in `lastError`; back-off doubles the interval up to 24 hours; resets on success. `410 Gone` disables the feed.
5. After wake or launch, feeds overdue by more than their interval are checked with a random delay of 0 to 60 s each.
6. Nearer networks: a redirect, enclosure or `.torrent` link that points nearer than the feed's own origin (internet to home network or this Mac, home network to this Mac) is refused before any contact, on every fetch including the first and the preview. A feed the owner adds at a local address is allowed for that network. The same rule holds for search-source results and for web seed redirects. Limit: a name that resolves to a local address is not caught, because the system's HTTP client reports the address only after the request.

---

## 3. Parsing

`XMLParser` (namespace-aware), tolerant of unknown elements. External entities are not resolved.

| Format | Item | Id | Title | Date | Enclosures |
|---|---|---|---|---|---|
| RSS 2.0 | `item` | `guid`, else enclosure URL, else `link` | `title` | `pubDate` (RFC 822, lenient) | `enclosure[url,length,type]`; `media:content[url,fileSize,type]`; `media:group/media:content` |
| Atom 1.0 | `entry` | `id` | `title` | `published`, else `updated` (RFC 3339) | `link[rel="enclosure"][href,length,type]` |
| RSS 1.0 (RDF) | `item` | `rdf:about` | `title` | `dc:date` | `enc:enclosure` |

Relative URLs resolve against `xml:base`, else the feed URL. Items with no http(s) enclosure are stored with `state = .skipped("no downloadable file")` and shown greyed out. Enclosures with type `application/x-bittorrent`, a `.torrent` path, or scheme `magnet:` create torrent jobs (spec/13 section 2). Until the torrent module is built they are skipped with reason "torrent not supported".

Feed title: `channel/title` or `feed/title`, set once on first successful fetch unless the owner edited it.

---

## 4. Deciding what to download

On the **first** successful fetch of a new feed: every item is marked `.seen` and nothing is downloaded, unless the owner ticked "Download existing items" when adding (then `keepLatest` applies, default 3).

On later fetches, for each item not seen before, in published order (oldest first):

1. Filters: title must match at least one `include` entry (if any) and no `exclude` entry. An entry wrapped in slashes (`/…/`) is a regular expression (`NSRegularExpression`, case-insensitive, 100 ms match timeout guard by limiting title length to 1,000 characters); otherwise a substring.
2. Size limits against the enclosure's declared length when present.
3. If `autoDownload` is off: state `.new` (shown with a "Download" button and counted in the sidebar badge).
4. If on: build a `JobDraft` per enclosure (usually one): URL, referrer = item link, destination per feed settings, category, `origin = .feed(id, guid)`, `startPaused`. Add through the queue. State `.queued(jobID)`.
5. `keepLatest`: only the newest N passing items of this refresh are queued; the rest are marked `.seen`.

Duplicate protection: the item id set, plus the queue's own URL duplicate check.

---

## 5. UI

### 5.1 Sidebar

Section "Feeds": one row per feed with a `dot.radiowaves.up.forward` symbol, a badge for `.new` items, and a warning glyph when `lastError` is set. Context menu: Refresh, Edit…, Mark All as Seen, Copy Feed Link, Disable/Enable, Remove….

### 5.2 Feed detail (replaces the downloads table when a feed is selected)

A table of items: Title, Published, Size, State (New / Downloading 42% / Downloaded / Skipped + reason). Double-click or the "Download" button queues an item; for a downloaded item it opens the file. Toolbar gains Refresh (Command-R) while a feed is selected. Header line: feed title, "Checked 5 minutes ago", next check time, last error if any.

### 5.3 Add / edit feed sheet

Fields: Feed link (validated by a test fetch showing title and item count); Check every (pop-up: 5, 15, 30 minutes, 1, 6, 24 hours); "Download new items automatically"; "Download existing items" with "newest N"; Include / Exclude token fields; size limits; Save to; "Create a folder for this feed"; Category; "Add paused".

File > "Add Feed…" (Option-Command-N). Dropping or pasting a URL that returns a feed content type onto the sidebar's Feeds section opens this sheet.

OPML import/export is not in version 1.

---

## 6. Acceptance tests

Feeds are served by `rangeserver` from fixture XML written for the tests.

| # | Case | Expectation |
|---|---|---|
| F1 | RSS 2.0 with enclosures | Items parsed with ids, dates, sizes. |
| F2 | Atom with `rel="enclosure"` links | Parsed. |
| F3 | Media RSS `media:content` | Parsed. |
| F4 | Malformed XML, 10 MiB+ body, XML with an external entity | Error stored, no crash, entity not fetched (server sees no request for it). |
| F5 | First fetch | Nothing queued; all seen. |
| F6 | New item on second fetch with `autoDownload` | Exactly one job with `origin = .feed`. |
| F7 | Same item again (guid unchanged, new URL) | Not queued again. |
| F8 | Include, exclude, regex, size filters | Table-driven. |
| F9 | `304` handling | Conditional headers sent; no reparse. |
| F10 | Server error | Back-off doubles; success resets. |
| F11 | Torrent enclosure and magnet link | A torrent draft is produced (skipped with reason only when the torrent module is absent). |
| F12 | `keepLatest = 2` with 5 new items | Newest 2 queued, 3 seen. |
| F13 | Manual clock: intervals of 5 and 30 minutes | Fetch counts correct over a simulated 2 hours. |
