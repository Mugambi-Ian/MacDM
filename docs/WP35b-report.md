# WP35b: connecting what the later torrent packages added

Branch `worktree-agent-a04bbe9a34190d6e2`, first pass. The features of the package that is being built at the same time come in a second pass.

## Done

- **Web seeds.** `CoreStack` gives the torrent client an engine of its own for them, which never gets speed limits. A torrent with a web seed and no peers completes in the app's process.
- **Trackers.** Add, remove, reorder, undo, show and copy addresses. Addresses are hidden until asked for, because they can hold passkeys. A list the owner changed stays as it is.
- **Inspector.** Comment, creator, date, both hashes, format; where peers come from; the exact piece map, pieces under way, availability; web seeds; a Speed tab with 30 minutes both ways; Open and a search field for files.
- **Settings > Torrents.** Switches for uTP and local discovery. Local discovery stays on by default.
- **Archives.** A failed extraction is notified (with "failed downloads" in the notification settings) and marked on the row, also in compact rows, with "Extract Again". A set's other parts say where it went. Settings asks to install MacDM again when its own 7-Zip is missing, and offers Homebrew's for other archives than RAR only.
- **Main window.** Sidebar group Torrents (All, Seeding, Downloading, Paused, Errored; Command-6 to 9), columns Download Limit, Tracker and Completed On.

## Defects seen on screen

| Number | Fix | Test |
|---|---|---|
| 1 | Default columns fit 800 points, the space beside the sidebar, and show typical content whole; Added is compact | `theDefaultColumnsShowTheirContentWhole`, `addedIsCompact` |
| 2 | `ByteCount` everywhere: "0 KB", "KB" | `sizesAreWrittenAsInTheFinder` |
| 3 | Rows take progress together with the summary | `rowsAndStatusBarChangeTogether` |
| 4 | One clock, ten seconds, for every relative date | `datesChangeOnlyWithTheClock` |
| 5 | Folders by icon and name, path in the help tag (Add, Settings, feed editor, details) | `aFolderIsShownByName` |
| 6 | "Remove completed downloads" is a pop-up button | `theRemovalChoicesKeepAnUnusualNumber` |
| 7 | No stripes while the list is empty | `theDefaultColumnsShowTheirContentWhole` |
| 8 | `loadSampleData` and the Debug menu are inside `#if DEBUG`, so a release build that used them would not compile. The menu's text is not in the release binary | Release build |
| 9 | "Extracted to …" on the row, a warning sign when something was left out, Show in Finder reveals the folder too | `ExtractionProblemTests` |

Two rows added within a second can still differ by one step ("now" and "10 sec ago") for one tick when the step falls between them.

## Left for the second pass

Per-torrent limits and "Limit"; download order; super-seeding; Set Location and Rename; Force Start; queue limits; Create Torrent; watch folder, pre-allocation, `.part`; blocklist and banned peers; proxy; statistics; skip hash check and top of the queue in the Add sheet; columns Availability and Upload Limit; Ban Peer and Add Peer, for which no public call exists.

## Ran

- `MACDM_SKIP_UI_TESTS=1 scripts/test.sh`: passed, with 1,007 package tests in 74 suites, then the app unit tests. The run before it failed in `FetchSessionTests.limitsAreHonoured` (two wall-clock limits, load average above 50) and stopped before the app tests; the test passed by itself and in the second run.
- `scripts/build.sh --release`: passed, before the last interface commit and the merge.

## Not verified

- **Nobody has seen these views.** They were laid out and drawn off screen, which shows only that doing so does not fail.
- Keyboard focus, VoiceOver, Increase Contrast, and how SwiftUI spreads the columns in the real window.
- UI tests were not run.
