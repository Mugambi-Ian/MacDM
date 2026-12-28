# MacDM — Master Specification

Version 1.0 of the spec, written 2026-12-27. Status: approved for build, except section 11 (cloud and device sync), which is undecided.

MacDM is a native macOS download manager that replaces Hyper Download Manager (HyperDM) on this Mac. It is a new application with its own download engine. It does not modify, patch, or reuse any HyperDM code or licence state; it only reads HyperDM's data files to import them.

This file is the entry point. Every agent reads this file in full, then the module file(s) named in its work package (see [spec/12-build-test-agents.md](spec/12-build-test-agents.md)).

---

## 1. Decisions already made by the owner

These were chosen by the owner and are not open for agents to change.

| # | Topic | Decision |
|---|---|---|
| D1 | Approach | New native Swift app. HyperDM's binary and licence are never touched. |
| D2 | Platform | macOS 26.0 and later only. SwiftUI, standard system controls, Liquid Glass via standard toolbars and sidebars. |
| D3 | Data sharing | One-time import of HyperDM jobs and settings, offered in the welcome window on first launch (D18). MacDM then keeps its own store. MacDM never writes to HyperDM's files. |
| D4 | Unfinished HyperDM downloads | Try to adopt their progress by decoding HyperDM's `.meta` progress files. See [spec/03-hyperdm-import.md](spec/03-hyperdm-import.md). |
| D5 | Turbo | Always on, no paywall, no licence code anywhere: up to 32 connections, dynamic re-splitting, mirror sources, no enforced caps. |
| D6 | Default connections | Adaptive: start at 8, climb to 32 while speed keeps rising, back off when the server refuses. |
| D7 | Main window | Sidebar + sortable table. Details of a download open in a popover. |
| D8 | Features | Categories and auto-sort; clipboard watching; menu bar item; schedules and speed limits; browser capture; SHA-256 check; auto-extract; streaming video; after-download actions; RSS feeds. |
| D9 | Browsers | Chrome family (Chrome, Brave, Edge, Arc) and Safari. Not Firefox. |
| D10 | Streaming video | HLS and DASH stream links only, merged with the installed ffmpeg. No page resolvers (no yt-dlp). No DRM-protected streams. |
| D11 | Distribution | Owner's own Mac only. Locally built, locally signed. No notarization, no update feed, no App Store. |
| D12 | Spec layout | This master file plus one file per module under `spec/`. |
| D13 | Delivery | Three milestones, M1 to M3 (section 6). A working app exists after M1. |
| D14 | Builders | Sonnet and Opus agents, assigned per work package in spec/12. |
| D15 | BitTorrent | `.torrent` files and magnet links are in scope (added 2026-12-27), with MacDM's own client. See [spec/13-bittorrent.md](spec/13-bittorrent.md). |
| D16 | Priorities | Ordinary downloads and torrents are the priority features and must be first-class before the app ships (owner, 2026-12-27). Streaming video is paused and disabled for version 1 (owner, same day): the HLS and DASH code stays in the package behind `Features.streamingVideo = false`, nothing in the app offers it, and work on it (including WP20) resumes only after version 1 is ready. |
| D17 | Archive tool | MacDM carries its own 7-Zip, built from the author's source with the RAR decoders by `scripts/build-7zz.sh` (owner, 2026-12-27). Homebrew's 7-Zip is built without them and cannot unpack compressed RAR archives, which is what the owner mostly downloads. The carried tool is used first, after a path the owner sets; installed tools remain the fallback. Its licences, including the unRAR licence (unpacking only), are in the app's resources. Extraction is tested on real archives made by RAR and WinRAR (`Packages/MacDMCore/Tests/Fixtures/rar`), RAR4 and RAR5. |
| D18 | Onboarding | A welcome window on the first launch: download folder, import from HyperDM and from the profiles of Chrome, Chromium, Brave, Edge, Arc and Vivaldi, and the steps for the browser extension (owner, 2026-12-27). Every step can be passed over; it comes once and can be opened again. A browser's files are only read, and only its profile names, download lists and list of extensions. See [spec/14-onboarding.md](spec/14-onboarding.md). |
| D19 | List and tree | The main table can show the downloads under the folders they are saved in (owner, 2026-12-27). spec/05 section 3.2. |
| D20 | Deleted | A completed download whose file is gone is "Deleted" and is shown only in its own list (owner, 2026-12-27). Derived by the app from the disk, not stored by the queue. spec/05 section 3.3. |
| D21 | Automatic retries | A download that fails because of an outage is tried again by itself, up to 15 times with growing waits (owner, 2026-12-28). spec/04 section 2. |
| D22 | Other apps | Import from other download managers and torrent apps (owner, 2026-12-28): Transmission, qBittorrent, Deluge, aria2 and Motrix, next to HyperDM in one sheet. Only formats that their own projects publish. Their files are only read; torrents arrive paused or complete, and none seeds by itself. See [spec/15-import-from-other-apps.md](spec/15-import-from-other-apps.md). |

### Undecided (do not build)

| # | Topic | State |
|---|---|---|
| U1 | Cloud storage upload targets | Owner picked the feature group but skipped the question of which providers. See [spec/11-cloud-and-device-sync.md](spec/11-cloud-and-device-sync.md). |
| U2 | Device sync meaning | Same: skipped. See spec/11. |

No agent implements U1 or U2 until the owner answers the questions listed in spec/11.

---

## 2. Goals and non-goals

### Goals

1. Feel like an Apple-made app: standard window, sidebar, table, toolbar, menus, keyboard shortcuts, Settings window, menu bar item, notifications, Quick Look, drag and drop, VoiceOver.
2. Download faster and more reliably than HyperDM's free tier on the same links: segmented multi-connection HTTP(S) with resume that survives quit, crash, sleep and network change.
3. Carry over the owner's HyperDM jobs, settings, and partial download progress without data loss or silent corruption.
4. Zero telemetry. No network request is ever made except to hosts the owner asked to download from, feeds the owner added, webhooks the owner configured, and, for torrents, the trackers, peers, and DHT nodes that BitTorrent requires (spec/13 section 8.1 names the three public bootstrap routers), the local router for port forwarding, and search sources the owner added.
5. Zero third-party Swift dependencies. External command-line tools (ffmpeg, 7zz) are optional, discovered at run time, never bundled.

### Non-goals for version 1

- FTP, SFTP, Metalink.
- For BitTorrent: any built-in list of search sites (search works only against sources the owner adds), peer country flags, and I2P or Tor transports. Everything else expected of a first-class torrent client is in scope (spec/13 section 20).
- Video page resolvers (yt-dlp and similar); live streams; DRM-protected streams of any kind.
- Licensing, accounts, trials, telemetry, crash reporting, auto-update.
- Localisation beyond English (strings still go in a String Catalog).
- Windows, Linux, iOS, or macOS older than 26.
- Writing to, repairing, or cleaning up HyperDM's files.
- Bypassing a server's access controls, rate limits beyond normal retry behaviour, or captcha gates.

---

## 3. Facts about this Mac (measured 2026-12-27)

| Item | Value |
|---|---|
| macOS | 26.5.1 |
| Xcode | 26.6 (17F113) |
| Swift | 6.3.3 |
| Homebrew | `/opt/homebrew/bin/brew` |
| ffmpeg / ffprobe | `/opt/homebrew/bin/ffmpeg`, `/opt/homebrew/bin/ffprobe` |
| bsdtar | `/usr/bin/bsdtar` |
| 7zz, unar, unrar, yt-dlp | not installed |
| HyperDM app | `/Applications/Hyper Download Manager.app`, version 0.10.9, bundle id `com.hyperdm.hdm`, Tauri (Rust + web view), universal binary |
| HyperDM data | `~/Library/Application Support/com.HyperDM.HDM/` containing `state.json`, `state.lock`, `hdm.sock` |
| HyperDM state | 9 jobs (3 running, 1 paused, 5 queued), 38 settings, all jobs are `.rar` parts in one folder, 8 connections each |
| HyperDM partials | 7 `.part` files with 7 `.meta` progress files; format decoded and validated (spec/03) |
| Project folder | `/Users/mugambi/Library/Devmode/MacDM` |

---

## 4. Architecture

### 4.1 Shape

```
+--------------------------------------------------------------+
| MacDM.app (SwiftUI, @MainActor AppModel)                     |
|  Main window | Settings | Menu bar extra | Notifications     |
+-------------------------+------------------------------------+
                          | async calls / AsyncStream events
+-------------------------v------------------------------------+
| MacDMCore (local Swift package, no UI imports)               |
|                                                              |
|  Models   Store    Queue     Engine    Import   Capture      |
|  (types)  (disk)   (which    (HTTP     (Hyper   (loopback    |
|                    jobs run) segments)  DM)     HTTP API)    |
|                                                              |
|  Media (HLS/DASH)   Post (verify, sort, extract, actions)    |
|  Feeds (RSS)                                                 |
+--------------------------------------------------------------+
        ^                                   ^
        | loopback HTTP + bearer token      | Process()
+-------+----------------+        +---------+-----------+
| Browser extension      |        | ffmpeg, 7zz, bsdtar |
| (Chromium + Safari)    |        | (optional, found at |
+------------------------+        |  run time)          |
                                  +---------------------+
```

### 4.2 Rules

1. `MacDMCore` never imports SwiftUI or AppKit. It is fully testable with `swift test` and drivable from the `macdm-cli` tool without the app.
2. The app target contains views, the `AppModel`, and thin adapters only. No download, parsing, or persistence logic lives in the app target.
3. Modules depend only downward in this order: `Models` < `Store` < `Engine` < `Media`, `Post`, `Feeds`, `Import`, `Capture` < `Queue`. `Import` also uses `Torrent`, which stands on `Models`, `Store` and `Engine`. `Queue` is the only module that orchestrates the others. No cycles.
4. All cross-module communication uses the public types and protocols in `MacDMModels`. Those are frozen in work package WP0 before parallel work starts; changing them afterwards requires the integrating Opus agent.
5. Swift 6 language mode with strict concurrency in every target. `@unchecked Sendable` is allowed only on the classes listed in spec/01 section 12, each with a comment naming the lock that protects it.
6. Logging through `os.Logger`, subsystem `local.macdm.app`, one category per module. URLs are logged with `privacy: .private`. Cookies, authorization headers, and tokens are never logged.

### 4.3 Identifiers and locations

| Item | Value |
|---|---|
| App name | MacDM |
| Bundle id | `local.macdm.app` |
| Safari extension bundle id | `local.macdm.app.safari` |
| URL scheme | `macdm://` |
| Application Support | `~/Library/Application Support/MacDM/` |
| Logs | unified log only (Console.app); no log files |
| Loopback API | `127.0.0.1:47611` (configurable) |
| Part-file suffix | `.macdmpart` |
| Default User-Agent | `MacDM/1.0 (Macintosh)` |

### 4.4 Repository layout

```
MacDM/
  SPEC.md
  spec/                         module specifications (this set)
  project.yml                   XcodeGen project description
  Packages/
    MacDMCore/
      Package.swift
      Sources/
        MacDMModels/
        MacDMStore/
        MacDMEngine/
        MacDMQueue/
        MacDMImport/
        MacDMCapture/
        MacDMMedia/
        MacDMPost/
        MacDMFeeds/
        MacDMTorrent/
        macdm-cli/              headless driver for tests and scripts
      Tests/
        MacDMModelsTests/ ... one test target per module
        Fixtures/               synthetic data only, never the owner's real data
  App/
    MacDM/                      SwiftUI app target sources, assets, Info.plist
  Extensions/
    WebExtension/               shared MV3 extension source (Chromium + Safari)
    SafariContainer/            appex target wrapping WebExtension
  Tools/
    rangeserver/                Python 3 stdlib test HTTP server
    bttracker/                  Python 3 stdlib test BitTorrent tracker
  scripts/
    build.sh  test.sh  run.sh  make-icon.swift
```

---

## 5. Module index

| File | Module | Milestone |
|---|---|---|
| [spec/01-engine.md](spec/01-engine.md) | Download engine and Turbo | M1 |
| [spec/02-models-and-storage.md](spec/02-models-and-storage.md) | Data model, persistence, secrets | M1 |
| [spec/03-hyperdm-import.md](spec/03-hyperdm-import.md) | HyperDM import and partial adoption | M1 |
| [spec/04-queue-schedule-limits.md](spec/04-queue-schedule-limits.md) | Queue, schedules, speed limits, power, network | M1 (queue), M2 (schedules) |
| [spec/05-ui-main-window.md](spec/05-ui-main-window.md) | Main window, sheets, Settings, menus | M1, extended in M2 and M3 |
| [spec/06-menubar-clipboard-notifications.md](spec/06-menubar-clipboard-notifications.md) | Menu bar item, clipboard watching, notifications, Dock | M2 |
| [spec/07-browser-capture.md](spec/07-browser-capture.md) | Loopback API, Chromium and Safari extension, URL scheme, Services, Shortcuts | M2 |
| [spec/08-streaming-video.md](spec/08-streaming-video.md) | HLS and DASH | M3 |
| [spec/09-post-processing.md](spec/09-post-processing.md) | Checksum, auto-sort, auto-extract, after-download actions | M1 (finalise, sort), M3 (rest) |
| [spec/10-rss.md](spec/10-rss.md) | RSS feeds | M3 |
| [spec/11-cloud-and-device-sync.md](spec/11-cloud-and-device-sync.md) | Undecided | none |
| [spec/12-build-test-agents.md](spec/12-build-test-agents.md) | Project setup, signing, test plan, work packages, agent rules | all |
| [spec/13-bittorrent.md](spec/13-bittorrent.md) | BitTorrent and magnet links | M3 |
| [spec/14-onboarding.md](spec/14-onboarding.md) | Welcome window, import from browsers, extension set-up | M3 |
| [spec/15-import-from-other-apps.md](spec/15-import-from-other-apps.md) | Import from Transmission, qBittorrent, Deluge, aria2, Motrix | M3 |

---

## 6. Milestones

### M1 — Working downloader

Engine with full Turbo, storage, queue (priority and concurrency only), HyperDM import with partial adoption, main window with sidebar, table, add sheet, details popover, basic Settings, finalise and category sort.

Exit test: the owner quits HyperDM, launches MacDM, accepts the import, and all 9 jobs appear paused with correct names, sizes, and adopted progress; resuming one downloads to a byte-correct file; quitting and relaunching MacDM mid-download resumes without re-downloading completed ranges.

### M2 — Lives in the system

Menu bar item, clipboard watching, notifications, Dock badge and progress, schedules, speed limits, network and power handling, loopback API, Chromium extension, Safari extension, `macdm://` scheme, Services menu entry, Shortcuts action, launch at login.

Exit test: a download started in Chrome and one started in Safari both land in MacDM; a schedule window pauses and resumes jobs at the right minute; a 1 MB/s global limit holds within 10 percent over 30 seconds.

### M3 — Extras

SHA-256 verification UI, auto-extract including multi-part RAR sets, after-download actions, HLS and DASH downloads, RSS feeds, BitTorrent and magnet links. Cloud and device sync only if the owner has answered spec/11 by then.

Exit test: a 3-part RAR set extracts automatically once the last part finishes; an unencrypted HLS VOD stream and a static DASH stream each produce a playable `.mp4`; a feed with an enclosure adds a job on refresh; a torrent and a magnet link each download to verified files between two local clients.

---

## 7. Cross-cutting requirements

### 7.1 Native feel (applies to every view)

- Only system controls, SF Symbols, system colours and materials. No custom window chrome, no web views, no custom-drawn buttons.
- Every action reachable from the toolbar is also in the menu bar with a keyboard shortcut and in the context menu where it applies.
- Follows system appearance (light, dark, tinted, increased contrast, reduce motion, reduce transparency). No theme setting.
- Window size, sidebar width, column order, widths, visibility, and sort order persist across launches.
- Full keyboard navigation and VoiceOver labels on every control and table cell.
- Numbers formatted with system formatters: `ByteCountFormatStyle` (file style), `Duration` units for time left, `Date.FormatStyle` relative for "Added".

### 7.2 Privacy and security

- No telemetry, analytics, crash upload, or licence check. No update check either, unless the owner turns it on or asks for one from the menu (spec/05 section 16; owner, 2026-12-28). HyperDM's `usage`, `sales`, `telemetry`, `usage_stats`, `crash_reports`, and `license*` fields are never imported and have no equivalent.
- Cookies and authorization headers live only in the secret store (spec/02 section 6), never in `jobs.json`, logs, notifications, webhook payloads, or environment variables of post-download commands.
- The loopback API binds to `127.0.0.1` only, requires a bearer token, validates `Host` and `Origin` (spec/07 section 3).
- Downloaded files get the quarantine attribute and "Where from" metadata, exactly as Safari sets them (spec/09 section 3).
- Commands and webhooks imported from HyperDM arrive disabled and must be re-enabled by the owner.

### 7.3 Robustness

- Any state on disk is written atomically (write to temp in the same directory, `fsync`, `rename`).
- A crash or power loss at any instant must leave every job resumable with no corrupt bytes counted as complete (spec/01 section 9).
- MacDM never deletes a user file without an explicit confirmation naming the file, with one exception: its own `.macdmpart` files when the owner removes a job and chooses "Delete partial file".

### 7.4 Performance targets

| Measure | Target |
|---|---|
| Idle CPU with no jobs | under 0.5 percent |
| CPU with 3 jobs at 32 connections on a 1 Gbit link | under 60 percent of one core for the engine |
| UI update rate | at most 4 per second per job; table stays at 60 fps while scrolling 5,000 rows |
| Memory | under 150 MB with 5,000 completed jobs in history and 3 active |
| Loopback throughput | 1 GiB from `rangeserver` with 16 connections in under 5 seconds, SHA-256 identical |
| Launch to interactive window | under 1 second with 5,000 jobs |

---

## 8. Glossary

| Term | Meaning |
|---|---|
| Job | One download: one output file (or one merged video). |
| Source | One URL that can supply a job's bytes. A job has one primary source and zero or more mirrors. |
| Segment | A half-open byte range `[start, end)` of the file with a `cursor` marking the next byte to fetch. |
| Connection | One TCP/TLS connection fetching one segment at a time. |
| Re-split | Giving an idle connection the back half of the largest remaining segment. |
| Part file | The in-progress output file, `<final name>.macdmpart`. |
| Resume sidecar | MacDM's JSON record of a job's segments, used to resume. |
| Adoption | Continuing a HyperDM partial download from HyperDM's `.part` and `.meta`. |
| Capture | A download handed to MacDM by a browser extension, clipboard, URL scheme, Service, or Shortcut. |
