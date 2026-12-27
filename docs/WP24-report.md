# WP24 report — RSS feeds

## Built

- `MacDMFeeds`: hardened XML reader (`SafeXML`), RSS 2.0 / Atom / RSS 1.0 reader
  (`SyndicationFeed`), `FeedParser`, filters and draft making, per-feed history in
  `feeds/<id>.json` (mode 0600), conditional fetching, and `FeedController` with its scheduler.
- App, in new files only: `Model/Feeds/` (`FeedsModel`, `FeedForm`) and `Views/Feeds/` (sidebar
  section, item table, add and edit sheet, token field, removal confirmation, "Add Feed…" button).
  **None of it is connected to the app yet.**

## To connect (integrator)

1. After the settings load, make `FeedController(environment:)` with the app's paths, settings
   store, `QueueController`, and live `SystemConditions`; make
   `FeedsModel(controller:settings:jobState:)` (`jobState` reads `AppModel.boxes`: status,
   fraction, `finalPath`); call `start()`, and `stop()` on quit.
2. **Required:** `AppModel.updateSettings` saves its own copy of `Settings`, which would write back
   an old `feeds` list. Before saving, take `feeds` from the store; also set
   `feedsModel.feedsDidChange = { model.settings.feeds = $0 }`.
3. `SidebarItem` gets `case feed(Feed.ID)`; `Sidebar` gets
   `FeedsSidebarSection(model:tag: SidebarItem.feed)`.
4. `MainWindow` shows `FeedDetailView(model:feedID:)` for that selection and applies
   `.feedPresentations(model)`; File menu gets `AddFeedButton(model:)`. The detail view binds
   Command-R, so check it against existing commands.
5. Pasting a link on the Feeds section (spec 5.3): call `presentAdd(url)`. Dropping is done.
6. The new strings are not yet in `Localizable.xcstrings`.
7. When `JobKind.torrent` exists, change `FeedRules.draftKind(for:)`
   (`Sources/MacDMFeeds/FeedRules.swift`). Items already marked "torrent not supported" stay so
   until the owner presses Download.

## Acceptance cases

F1–F13 pass, as tests named after them in `Tests/MacDMFeedsTests/AcceptanceTests.swift`, served by
`rangeserver` on loopback with the manual clock. F11 is checked against a fake queue, both
refusing magnets (as today's queue does) and accepting them.

## Choices and deviations

- Of the files in one `media:group`, only the default (else first) is taken. Article images are
  ignored when the item has another file.
- A magnet or `.torrent` item link counts as a file when the item has no enclosure.
- A `.torrent` address is, until the torrent module exists, submitted as is, so today's queue
  downloads the `.torrent` file itself. A magnet is refused and the item says why.
- All overdue feeds, not only those overdue by more than one interval, get the 0–60 s delay, at
  launch, wake, clock change, and when the network returns.
- Checks also wait on an expensive network when that pause setting is on. A manual Refresh is not
  held back by the network.
- The 20 s timeout is the idle timeout; a whole fetch is limited to 60 s.
- A regular expression is also stopped after 100 ms: an include then fails, an exclude matches.
- `add` stores nothing when the first fetch fails.
- An item first listed without a file is treated as new when it gains one.
- A feed with no stored history (new, or a damaged file) downloads nothing.
- The feed's own subfolder is created before submitting; a missing parent is not.
- A queued item whose job was removed reads "Removed from the list" and can be downloaded again.

## Limits

- A proxy that needs a password is not supported for feeds: `FeedEnvironment` has no secret store.
- The controller and the app both rewrite `settings.json` as a whole; step 2 narrows but does not
  close the window in which one overwrites the other.

## Verified, and not

- Ran: `scripts/test.sh` with `MACDM_SKIP_UI_TESTS=1`; the app builds without warnings.
- The three views were rendered offscreen once with sample data by a temporary test, since
  removed. They have not been used in the running app: no clicking, typing, dropping, context
  menus, or VoiceOver. `FeedsModel` and `FeedForm` have no tests in the repository.
- No feed from a real server, no HTTPS, and no proxy has been tried. The 20 s timeout is set on
  the request but not exercised.
