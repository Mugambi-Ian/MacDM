# WP35b: connecting what the later torrent packages added

Branch `worktree-agent-a04bbe9a34190d6e2`. The first pass is described first, then the second.

## Done

- **Web seeds.** `CoreStack` gives the torrent client an engine of its own for them, which never gets speed limits. A torrent with a web seed and no peers completes in the app's process.
- **Trackers.** Add, remove, reorder, undo, show and copy addresses. Addresses are hidden until asked for, because they can hold passkeys. A list the owner changed stays as it is.
- **Inspector.** Comment, creator, date, both hashes, format; where peers come from; the exact piece map, pieces under way, availability; web seeds; a Speed tab with 30 minutes both ways; Open and a search field for files.
- **Settings > Torrents.** Switches for uTP and local discovery. Local discovery stays on by default.
- **Archives.** A failed extraction is notified (with "failed downloads" in the notification settings) and marked on the row, also in compact rows, with "Extract Again". A set's other parts say where it went. Settings asks to install MacDM again when its own 7-Zip is missing, and offers Homebrew's for other archives than RAR only.
- **Main window.** Sidebar group Torrents (All, Seeding, Downloading, Paused, Failed; Command-6 to 9), columns Download Limit, Tracker and Completed On.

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

## Second pass

- **Each torrent.** Torrent Info has an Options tab: both limits, exemption from the limits for all, peers, upload slots, order, first and last pieces, Force Start, seeding, super-seeding while it seeds. Download > Torrent and the context menu have the same, with "Limit" presets and Custom; peers and slots are only in the tab. Quick changes one after the other are applied in turn to what the queue has then.
- **Files.** Set Location, Rename (inline for one file), Check Files, all with progress and a way to stop on the row and in Torrent Info. Missing or damaged files are explained with Locate and Download Again. Remove and Move Data to Trash names what could not be moved.
- **Create Torrent.** File > Create Torrent…, by panel or drop.
- **Settings > Torrents.** Queue, disk space, `.part`, watch folder with its problems (also notified, with "failed downloads"), blocklist, banned peers, proxy, statistics.
- **Add sheet.** Skip the hash check, add to the top of the queue.
- **List.** Columns Availability and Upload Limit, hidden at first; "Queued for seeding"; "Moving files… 25%".
- **Settings numbers** can be typed, with the stepper beside the field.
- **Help** describes what the app does now. The message for `FeedError.nearerAddress` is in the catalog.

## Pictures of the views

`ViewPictures` in the app's unit tests draws the real views with made-up data, at 2x, in light and dark. It is skipped unless a folder is named:

```
TEST_RUNNER_MACDM_VIEW_PICTURES=<folder> xcodebuild test -project MacDM.xcodeproj -scheme MacDM -derivedDataPath build/DerivedData -only-testing:MacDMTests/ViewPictures
```

Files are named `<view>-<state>-<light|dark>.png`; `Lower` in a name is the same view scrolled to its end. Views that need a window are drawn in one outside the screen.

- Not drawn: the tab bar of the Settings window, glass, popover arrows, and the colours of an active window (tints and sidebar text look grey).
- The pictures led to corrections in the list, details, inspector, Add, Create Torrent, menu bar, search, feeds, Settings and quit warning. One was a layout loop in the legend of the peer flags that ended the app.

## Third pass

- One word for one state ("Failed", "Paused", "Moving 35%"), alerts with a title and a next step (`AppAlert`), piece sizes in binary units through `Format.pieceLength`, a tracker table that fits 760 points, captions inside their rows, and notes that say what the proxy covers.
- Peers tab: "Add Peer…" and "Ban Peer" (button and row menu, asked first), through `TorrentFacade.addPeer` and `banPeer`. A peer added by hand has the source "Added by you".
- Trackers tab and details: a tracker that is not asked because it is on this Mac or the local network says so ("Not asked", with the whole reason under the table). The client reports it as `failed` with a fixed sentence, which `TrackerValue.refusal` repeats; a test fails when the two differ.

## For the torrent reviewer

Written before the follow-up of the review, which has dealt with these points.

A stored blocklist that cannot be read **leaves the filter off** (`BlocklistKeeper.load`), so every peer is let in. The integrator decided the opposite. Settings tells the truth today ("may not be blocked"). When the client refuses everybody, set `BlocklistStatus.refusesEverybody`; the wording for it is there and tested. Also, `lastError` does not say whether the stored list or a later download failed, so Settings cannot be exact about "damaged".

For a moment after a seed begins, its row says "Seeding" while the client is still opening it. In that moment Check Files is dropped without a word, Rename is refused, and switching super-seeding on is lost: the client's first report still has the old options, and `takeTorrentState` lets it turn super-seeding off, while the session keeps it on.

Check Files on a seeding torrent whose folder is gone ends as "damaged", not "files missing". The queue now corrects that when the repair is refused and nothing is left at the torrent's place. When only some of its files are gone they count as damaged and are downloaded again.

"Locate" right after Check Files found files missing can be refused with "This is not possible right now." for a moment, until the check has let go of the torrent.

## Left out

- Create Torrent: cancelling is not tested in the app (the queue's own tests do).
- A torrent's peers and slots are not in the menus.

## Ran

First pass:

- `MACDM_SKIP_UI_TESTS=1 scripts/test.sh`: passed, with 1,007 package tests in 74 suites, then the app unit tests. The run before it failed in `FetchSessionTests.limitsAreHonoured` (two wall-clock limits, load average above 50) and stopped before the app tests; the test passed by itself and in the second run.
- `scripts/build.sh --release`: passed, before the last interface commit and the merge.

Second pass, with `build/integration` merged:

- `MACDM_SKIP_UI_TESTS=1 scripts/test.sh`: passed, with 1,137 package tests in 89 suites and 316 app unit tests. Two runs before it failed. The first found an old expectation about the Trash, tests of this package that acted before the client had opened a seed, and a real fault in the order of Force Start and other options; all are fixed. The second found that the queue's new check for missing files came too early (T62), also fixed. The other failures (T58, `addingManyLinksToALongListIsQuick`, `aFileChangedWithoutAnySignIsNoticedOnResume`, `quitThenRelaunchResumesWithNothingLost`) came at load averages of up to 200, and did not come back.
- `scripts/build.sh --release`: passed.

Pictures, with `build/integration` merged:

- `MACDM_SKIP_UI_TESTS=1 scripts/test.sh`: passed, with 1,137 package tests in 89 suites and 316 app unit tests; the 11 tests of `ViewPictures` were skipped, as they should be.
- `ViewPictures` with a folder: passed, 208 pictures.

Third pass, with `build/integration` merged:

- `MACDM_SKIP_UI_TESTS=1 scripts/test.sh`: passed, with 1,178 package tests in 91 suites and 322 app unit tests; the 11 tests of `ViewPictures` were skipped, as they should be. Earlier runs failed in package tests this work does not touch: `updateLinkKeepsOldSecretsFromTheNewSite`, `T35_renewalFailsAndTheMappingRunsOut`, `withoutAListingTheFreeSpaceIsTheLimit`. Each passed by itself. The causes were not looked for.
- `scripts/build.sh --release`: passed.

## Not verified

- **Nobody has seen these views in the running app.** They were looked at as pictures drawn off screen.
- Keyboard focus, VoiceOver, Increase Contrast, and how SwiftUI spreads the columns in the real window.
- UI tests were not run.
