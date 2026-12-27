# WP28 report — torrent integration and remaining wiring

Contract changes: `docs/contract-changes.md`. Symbols: `docs/contracts.md`.

## Built

1. **Queue.** Torrent jobs run on `TorrentClient` through `TorrentDownloading`: start, pause, resume, cancel, remove,
   restart, limits, network changes, shutdown. Seeding continues on a completed job, without a slot, by its policy.
   Orphaned metainfo and resume files are deleted at launch.
2. **Inputs.** `.torrent` files and magnet links from the Add sheet, paste, drop, Dock, File > Open Torrent File,
   clipboard, `macdm://`, Services, App Intents, the capture server, feeds, and search. Info.plist declares both with
   the role Viewer and, for the file, the rank Alternate. Launch Services is not asked for anything.
3. **Add sheet.** Torrent variant: name, sizes, file outline with check marks and priorities, seeding, speed limit.
   A magnet link asks peers for its files and can be added meanwhile. A torrent that is listed offers its trackers.
4. **Main window.** Sidebar "Torrents" and "Seeding"; five columns; a Torrent submenu; the details popover's torrent
   part; uploads in the status bar and the menu bar panel.
5. **Settings > Torrents.**
6. **Safety.** `TorrentAccess` is the one place that names `NetworkPolicy.live`, and debug builds do not contain it.
7. **After downloads.** `AfterAllCoordinator` and the extraction notices are installed with `LiveServices`; Extract,
   Verify Checksum and Keep Anyway work; the archive password prompt is connected.
8. **Search.** Sidebar, Settings tab, and the way to the Add sheet. Files stored by search are deleted once read.
9. **Strings and contracts** are brought up to date.

## Decisions

- A magnet link opened from a browser asks nobody until the owner presses "Get Information" or adds it.
- One info-hash is one job. "Download Again" is not offered in the sheet for a torrent.
- A finished single-file torrent goes through the normal stages. A torrent with several files is only sorted and
  revealed: no command, webhook, or extraction.
- "Copy Magnet Link" leaves out the trackers of a private torrent unless the link it was added with had them.
- "Remove and Delete File" moves a torrent's folder to the Trash.
- The global limit is split between torrents and other downloads by use. It is not one shared bucket.
- The sheet asks for a magnet link's files at once, so spec/13 section 10.1's "Choose files after information
  arrives" is not there. "Choose Files" on the job does the same later.
- `.torrent` files opened from Finder now wait their turn behind an open sheet instead of replacing it.

## Left for later packages

- Limits of active torrents as settings (5 downloads, 10 seeds, 15 in all are fixed), the slow-torrent rule, and
  Force Start as its own command (spec/13 section 20.11). Start Now ignores the limits.
- `TorrentClient.checkpoint()`: the queue calls it before sleep, but the default does nothing. At most the last few
  seconds of progress are checked again.
- Editing trackers in the sheet and the popover, peer rows, the inspector window, torrent creation, the uTP setting.
- Changing the files of a completed torrent; moving a torrent that is partly downloaded.
- Commands, webhooks and extraction for torrents with several files.
- `TorrentLink` is the name of an enum in `MacDMModels` and of a struct in `MacDMSearch`. One should be renamed.

## Ran

- `MACDM_SKIP_UI_TESTS=1 scripts/test.sh`: passed. 829 package tests. The app's unit tests print no count there;
  a separate run just before showed 243.
- Two earlier package runs failed or hung on a very busy Mac (load average 40 to 110). See below.
- `scripts/build.sh --release`: builds, so the branch that names the live policy compiles. It was never run.
- `scripts/run.sh` with a temporary data folder: started, listened only on the capture port on loopback, and was gone
  about 2 seconds after it was asked to quit. No torrent was active in that run.

The proof tests are `App/MacDM/Tests/Unit/TorrentAppTests.swift` and `TorrentModelTests.swift`. T22 and T23 pass.

## Tests that depend on how busy the Mac is

- `P6_aSetBeingAddedIsGivenTenSeconds` (MacDMPostTests) loops for ever when ten real seconds pass before the stage
  looks at the job's age, because the stage then never sleeps on the manual clock. It blocked one whole run.
- `T5`, `T16`, `T30`, `T32` and `T35` (MacDMTorrentTests) each ran out of time once.
- Three torrent tests of MacDMQueueTests did too. Their helper now waits two minutes instead of ten seconds.

## Not verified

- Nothing was looked at or clicked. The new views were only laid out without a window.
- No real peer, tracker, router, DHT node, browser, or search source.
- Opening a magnet link or a `.torrent` file through the system; only the code it leads to.
- The archive password prompt, the after-all countdown, and the forwarding status with a real router, in the app.
- Sleep and wake with a real torrent; quitting while a real tracker does not answer.
