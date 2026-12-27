# WP35 report — torrent inspector (first half)

## Built

- Torrent inspector window (spec/13 section 20.18): one window that follows the selection, with the tabs
  General, Trackers, Peers, Files and Pieces. Code in `App/MacDM/Model/Inspector/` and
  `App/MacDM/Views/Torrent/Inspector/`.
- Get Info (Command-I, the context menu, the toolbar) opens it for a torrent.
- Updates are diffed (`LiveRows`, `FileOutline`): a row keeps its identity and is written only when what it
  holds changes. The main list no longer writes a row whose torrent numbers did not change.
- Strings are in `Localizable.xcstrings`; two shortcuts were added to the help page.
- No public symbol was added to the package, and nothing under `Packages/` was changed.

## Acceptance

| Case | State |
|---|---|
| T70 | Pass at model level, `App/MacDM/Tests/Unit/InspectorTests.swift` (`T70_…`). What it covers is listed below. |

T70 as tested: peers with 500 and 5,000 rows (rows written per update), sorting and selection; tracker rows;
files with 100,000 entries (rows written per update); the piece map for 10, 20,000 and 100,000 pieces (cells
bounded); 500 torrents in the main list (rows redrawn per second); no tracker or file table rebuild on a
progress report; one running torrent inside the test process with a seeder and a tracker on this Mac.
"Responsive" is shown by counting operations only. No frame time or scrolling was measured.

## Decisions

- Only Get Info opens the window. Double-click, Return and Space on an unfinished torrent still open the
  popover, which is unchanged.
- One section switcher (segmented control) with Command-Shift-[ and ]. The tab is remembered. The window does
  not open by itself at launch.
- The window asks the queue for a snapshot once a second, and only while it exists.
- Trackers: hosts only. DHT and peer exchange rows are left out for private torrents; their number is the
  connected peers found that way. "Leechers" is shown next to seeds and peers.
- Flag letters are MacDM's own (I, W, C, U, O, S, F), with a legend. They are not another client's letters.
- The peers table has "Connection" (TCP or uTP, and incoming) where the brief asked for a source.
- Files: choices can be changed only where "Choose Files…" is enabled (not for a completed torrent). One file
  always stays chosen. Space toggles the selected rows. Reveal is offered for completed torrents only,
  because the part folder of an unfinished one is not known to the app.
- Pieces: built from the piece runs of the job's progress, at most 500 of them. Where the client has joined
  runs, the view says that positions are approximate. For a completed torrent with unchosen files the map is
  worked out from the file lengths; with padding files between them every piece is shown as there. The map
  draws at most 4,096 squares.

## Not there because the data is not exposed

| Missing | Where it belongs | What is needed |
|---|---|---|
| Comment, creator, creation date | General | `TorrentState` or the snapshot; `Metainfo` does not read them |
| Version 2 info hash, format version | General | `TorrentState` has one hash |
| Time active, time seeding (accumulated) | General | A counter saved with the job. Only "Seeding since" is shown |
| Peer source (tracker, DHT, exchange, incoming) | Peers, column | `PeerRow.source`; the client knows it (`KnownPeer.origin`) |
| Exact piece map (one state per piece) | Pieces | A bitfield or per-piece states in the snapshot |
| Piece map while paused, queued or seeding with unchosen files | Pieces | The same |
| Availability per piece (bar), list of pieces in progress | Pieces | Piece availability counts and started pieces |
| Local discovery row | Trackers | A count in the snapshot |
| Port forwarding in the General tab of a sample-data run | General | Nothing; it needs the real queue |

## Controls left for the follow-up

| Control | Where it belongs |
|---|---|
| Download, upload, peer and slot limits; exempt from the global limit | General; Torrent context menu "Limit" |
| Download in order; first and last pieces first | General; context menu; Add Torrent sheet |
| Super-seeding | General; context menu; Settings > Torrents > Seeding |
| Set Location…, Rename… | General, Files, context menu |
| Add…, Remove, reorder trackers; Show Address and copy it | Trackers, buttons and context menu |
| Ban Peer, Add Peer… | Peers, context menu |
| Open a file, Rename…, search field for large torrents | Files |
| Speed tab (30 minutes of download and upload) | Inspector; upload history is not kept yet |
| Force Start | Context menu |
| Queue limits, ignore slow torrents | Settings > Torrents > Limits |
| Create Torrent… | File menu |
| Watch folder, pre-allocation, `.part` suffix | Settings > Torrents > Files |
| Blocklist, banned peers | Settings > Torrents > Privacy |
| Proxy use | Settings > Torrents > Connection |
| Statistics | Settings > Torrents > Statistics |
| Columns Availability, Upload Limit, Download Limit, Tracker, Completed On | Main window |
| Sidebar group Torrents with Downloading, Paused, Errored | Sidebar |
| Skip hash check, add to top of queue | Add Torrent sheet |
| Total upload speed and seeding count | Menu bar panel (check what WP28 already shows) |

## Ran

- `MACDM_SKIP_UI_TESTS=1 scripts/test.sh`: passed. Range server and reference tool tests passed, 829 package
  tests in 58 suites, and 263 app unit tests (20 of them in the two inspector suites). `build/integration` had
  no commits that this branch lacked.
- `scripts/build.sh` (debug): no errors or warnings in project code.

## Not verified

- **Nobody has seen these views.** They were laid out and drawn into an off-screen bitmap, which only shows
  that doing so does not fail.
- The app was not launched by hand: opening the window, Command-I, keyboard focus, VoiceOver reading, the
  sort announcement, Increase Contrast, light and dark appearance, and whether the window keeps its size.
- Whether SwiftUI's `Table` stays smooth with 500 changing rows or a folder of many thousand files expanded.
- UI tests were not run.
- No release build.
