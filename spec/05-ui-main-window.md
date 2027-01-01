# 05 — Main Window, Sheets, Settings, Menus

Target: `App/MacDM`. Milestones: M1 (sections 1 to 9, 11, 12), M2 and M3 additions marked. Builder: Sonnet, reviewed by Opus.

Chosen layout (decision D7): sidebar on the left, sortable table on the right, details in a popover.

```
+--------------------------------------------------------------------------------+
| (o)(o)(o)   [+] [Pause] [Resume] [Remove]     [tortoise]        [ Search     ] |
+-------------+------------------------------------------------------------------+
| LIBRARY     | Name                 Size     Progress      Speed    Time left   |
|  All      9 |------------------------------------------------------------------|
|  Active   3 | [rar] file.part01    10.6 GB  [=====>   ] 62%  4.1 MB/s  12 min  |
|  Queued   5 | [rar] file.part02    10.6 GB  [=>       ] 12%  3.8 MB/s  41 min  |
|  Completed  | [rar] file.part03    10.6 GB  Queued          --        --       |
|  Failed     | [dmg] Installer.dmg  812 MB   Completed       --        --       |
|             |                                                                  |
| CATEGORIES  |                                                                  |
|  Video      |                                                                  |
|  Music      |                                                                  |
|  Documents  |                                                                  |
|  Archives 9 |                                                                  |
|  Apps       |                                                                  |
|  Images     |                                                                  |
|  Other      |                                                                  |
+-------------+------------------------------------------------------------------+
| 3 active - 7.9 MB/s                       412 GB free - Downloads pause 07:00  |
+--------------------------------------------------------------------------------+
```

---

## 1. App structure

```swift
@main struct MacDMApp: App {
    @State private var model = AppModel()             // @Observable, @MainActor
    var body: some Scene {
        Window("MacDM", id: "main") { MainWindow() }  // single window, not WindowGroup
            .commands { MacDMCommands() }
        Settings { SettingsView() }
        MenuBarExtra { MenuBarContent() } label: { MenuBarLabel() }   // M2, spec/06
            .menuBarExtraStyle(.window)
    }
}
```

`AppModel`:

- Owns the core objects (stores, engine, queue controller, capture server) and starts them in `init` via a `Task`.
- Subscribes to `QueueController.events()` and keeps `jobs: [Job.ID: JobRow]`, `order: [Job.ID]`, `summary: QueueSummary`.
- `JobRow` is a value type holding the `Job` plus the latest `JobProgress` fields needed by the table. Progress updates are coalesced: the model applies at most one update per job per 250 ms.
- Exposes intent methods that forward to the queue controller (`add`, `pause`, `resume`, ...). Views never touch core objects directly.
- Derived, cached collections per sidebar filter, recomputed only when membership changes, not on progress ticks.

Closing the main window does not quit the app when `keepRunningWhenWindowCloses` is on (default) and the menu bar item is shown; otherwise standard behaviour. `applicationShouldHandleReopen` reopens the window.

---

## 2. Sidebar

`NavigationSplitView` with a `List(selection:)` in `.sidebar` style.

Section "Library":

| Item | SF Symbol | Filter | Badge |
|---|---|---|---|
| All | `tray.full` | every job | count |
| Active | `arrow.down.circle` | running, processing | count |
| Queued | `clock` | queued, waiting, paused | count |
| Completed | `checkmark.circle` | completed | none |
| Failed | `exclamationmark.triangle` | failed | count, only when above 0 |
| Deleted | `trash` | completed, and the file is no longer where it was saved (section 3.3) | none |

Section "Categories": Video (`film`), Music (`music.note`), Documents (`doc.text`), Archives (`archivebox`), Apps (`app.badge`), Images (`photo`), Other (`questionmark.folder`). Badge: count of non-completed jobs in the category; hidden when 0.

Section "Feeds" (M3, spec/10): one row per feed, plus "Add Feed…" in the section's context menu.

Behaviour:

- Single selection. Default: All. Selection persists with `@SceneStorage`.
- Dropping URLs or text on a category row adds the downloads with that category forced (`autoCategory = false`).
- Sidebar width 180 to 280 points, default 200, collapsible with the standard toolbar button and Control-Command-S.

---

## 3. Table

SwiftUI `Table` with `TableColumnCustomization` persisted in `@AppStorage("tableColumns")`.

| Column | Content | Default width | Sort key | Default visible |
|---|---|---|---|---|
| Name | File-type icon (16 pt, `NSWorkspace.shared.icon(for: UTType)`), name; secondary grey line only when there is something to say: "Waiting for schedule", "Waiting for network", "Verifying…", "Extracting…", error message | flexible, min 220 | name, localised standard compare | yes (cannot be hidden) |
| Size | Total, or "received of total" while running, or "—" when unknown | 110 | total bytes | yes |
| Progress | `ProgressView(value:)` linear with percent text to the right; for non-running states a text: Queued, Paused, Completed, Failed | 170 | fraction, then status | yes |
| Speed | e.g. "4.1 MB/s"; "—" when not running | 90 | bytes per second | yes |
| Time Left | e.g. "12 min"; "—" | 90 | eta | yes |
| Connections | "16" or "16 of 32" when adaptive is still climbing | 90 | active connections | no |
| Added | relative date ("2 hours ago"), full date in tooltip | 120 | `createdAt` | no (owner, 2026-12-27) |
| Category | name | 90 | category | no |
| Host | primary URL host | 140 | host | no |
| Priority | High, Normal, Low (priority above 0, 0, below 0) | 70 | priority | no |

Rules:

- Default sort: manual queue order (the order jobs will start). Clicking a column header sorts by it; choosing View > Sort By > Queue Order returns to manual order. Drag-reordering rows is enabled only in queue order and calls `move`.
- Multiple selection with standard Shift and Command behaviour. Command-A selects all in the current filter.
- Row height: standard; `compactRows` setting switches `.controlSize(.small)` and hides the secondary line unless there is an error.
- Progress bar tint: accent while running, secondary while paused, green is not used (completed rows show text only), red text for failed.
- Numbers use monospaced digits so columns do not jitter.
- A download that waits to be tried again by itself (spec/04 section 2) says "Retrying" in Progress, and under its name why it failed and when it is tried again: "The connection to the server failed. Trying again at 23:41, attempt 3 of 15." It is among the queued downloads, not the failed ones, and no notification is sent for it.
- Empty states (`ContentUnavailableView`): All — "No Downloads" with "Paste a link, drag one here, or click +"; Failed — "Nothing Failed"; search with no match — the standard search empty state.
- Search (`.searchable`, toolbar placement) filters by name, host, and URL substring, case and diacritic insensitive. Command-F focuses it.
- Double-click: completed job opens the file; any other job opens the details popover.
- Return: same as double-click. Space: Quick Look for completed jobs (`quickLookPreview`), details popover otherwise.
- Delete key: Remove (section 7).
- Drag out: completed rows can be dragged to Finder or other apps as file URLs.
- Drop in: URLs, text containing URLs, `.webloc` and `.url` files, anywhere on the table (section 6).

### 3.1 Context menu (also the Download menu)

In order, with separators between groups; items are disabled, not hidden, when they do not apply:

1. Open — Show in Finder — Quick Look
2. Resume — Pause — Start Now — Retry
3. Get Info (opens the details popover) — Copy Link — Copy File Path
3a. Rename… — Move To… (section 3.2.1; for a download of any kind, torrents included)
4. Update Link… — Add Mirror… — Set Speed Limit ▸ (None, 500 KB/s, 1 MB/s, 5 MB/s, Custom…) — Connections ▸ (Adaptive, 1, 4, 8, 16, 32, 64, 128, 256)
5. Priority ▸ (High, Normal, Low) — Move to Top — Move to Bottom
6. Category ▸ (the seven, plus Automatic)
7. Verify Checksum… (M3) — Extract (M3)
8. Download Again — Remove — Remove and Delete File…

### 3.2 List and tree (owner, 2026-12-27)

The table shows the downloads under the folders they are saved in (Tree, the default on a new installation: owner, 2026-12-27), or one after the other (List). The switch is a segmented control in the toolbar and View > Show As; the choice is kept.

- A download's folder is the folder of its file once it is complete, and its destination before that.
- Folders are rows that open and close (`DisclosureTableRow`); all are open at first, and what the owner closed stays closed. View > Expand All Folders and Collapse All Folders.
- The tree begins where the downloads are: what all folders have in common is not a row, and a folder that holds no download itself and leads to one folder only is joined with it ("a/b/c"). A row at the top says its path from the home folder ("~/Downloads").
- Folders are in the order of the Finder and come before the downloads of their folder, which are in the table's sort order.
- A folder's row says its name, the size and the number of the downloads under it, and while any runs their speed together and the time left for all of them (section 11). The whole path is its help tag.
- A selected folder stands for the downloads under it: the toolbar, the Download menu and the context menu act on them. Double-click and Return open or close it.
- The filters of the sidebar and the search work as in the list; folders without a match are not shown.
- Rows are not reordered by dragging in the tree. Dropped on a folder they are moved into it (section 3.2.1).

#### 3.2.1 Folders and names (owner, 2026-12-29)

The folders of the tree are the folders on disk, so making, renaming and filling them is done on disk. Nothing here ever replaces a file or folder that is there already, and nothing is done to a download while its file is being put in its place, checked or extracted: the owner is told to try again afterwards.

- **New Folder…** (context menu of a folder row; File > New Folder…, Shift-Command-N, which uses the selected folder, the folder the selected downloads share, or the only folder at the top): asks for a name and makes an empty folder in that folder. It is a row from then on, "No downloads" while it is empty, and is never joined with another row. MacDM remembers the folders made here; one that is gone from the disk stops being a row at the next look at the disk (section 3.3). Empty folders are shown in All, and in another list while that has rows; not during a search.
- **Rename Folder…** (context menu of a folder row): the folder on disk gets the new name in one step, with all that is in it, also what MacDM did not download. Every download in it or below it follows: the finished file, the destination, the partial file, a torrent's data and its record, and the folder an archive was extracted into. A download that is running there, or a torrent that is seeding, is stopped first, and goes on by itself once the folder has its name; what it had is kept. Not renamed: a folder of macOS (the home folder and what is above it, Desktop, Documents, Downloads, Movies, Music, Pictures, Public, Applications, the Library), a whole disk, and the folder that new downloads are saved in or the watch folder, with what is above them. A joined row ("a/b/c") renames its last folder. A folder that is not on disk yet, because nothing has begun there, is renamed in the list only.
- **Rename…** (one download): a finished file is renamed on disk, and the row with it; a download that is not finished keeps the name of its partial file and gets the new name when it is complete; a torrent is renamed as in spec/13 section 20.12. A name that differs only in the case of its letters is allowed.
- **Move To…** (any number of downloads; asks for the folder), and **dropping rows on a folder row**: a finished file is moved, to another disk by copying it under a hidden name that becomes the real one only when the copy is whole; a torrent moves with all it has (spec/13 section 20.12); a download that is not finished is only bound for the new folder, and what it has stays where it is until it is complete (spec/09), so a running one goes on after a moment's stop. Downloads that are in the folder already are left out. After the first that cannot be moved, the rest stays where it is and the owner is told why.
- Folders themselves are not moved into other folders here.
- Names: one name without `/` or `:`, not empty, not beginning or ending with a dot or a space.

### 3.3 Deleted (owner, 2026-12-27)

A completed download whose file is no longer where it was saved is Deleted. It is not a status the queue stores: the app looks for the files at launch, every 30 seconds, and when it comes to the front.

- A deleted download is in the sidebar's Deleted list and in no other: not in All, Completed, the torrent lists or its category.
- Its Progress says "Deleted", its second line "The file was moved or deleted".
- An archive that was extracted is not deleted while the folder that came out of it is there.
- A file on a disk that is not connected is not deleted.
- When the file is back, or the download is downloaded again, it returns to the other lists.
- Remove and Download Again work on it as on any completed download.

---

## 4. Toolbar

Standard unified toolbar, customisable (`.toolbar(id: "main")`).

| Item | Symbol | Action | Shortcut |
|---|---|---|---|
| Add | `plus` | Add sheet (section 5) | Command-N |
| Pause | `pause.fill` | Pause selection; if nothing selected, Pause All | Command-. |
| Resume | `play.fill` | Resume selection; if nothing selected, Resume All | Command-Return |
| Remove | `trash` | Remove selection | Delete |
| Limit | `tortoise` (filled when on) | Toggle `limitEnabled`; long-press or secondary click shows a menu of limits | Command-L |
| Show in Finder | `folder` | Reveal selection | Shift-Command-R |
| Get Info | `info.circle` | Details popover | Command-I |
| Search | system search field | | Command-F |

Default set: Add, Pause, Resume, Remove, flexible space, Limit, Search.

---

## 5. Add sheet

Opens from Add, Command-N, paste (Command-V in the table), drop, `macdm://`, and "Add from Clipboard". Pre-filled with any URLs found.

Fields:

| Field | Control | Notes |
|---|---|---|
| Links | multi-line `TextEditor`, 4 lines | One URL per line. Invalid lines are underlined and listed under the field. |
| Treat extra lines as | segmented: "Separate downloads" (default) / "Mirrors of the first" | Only shown with 2 or more URLs. |
| Save to | path control with "Choose…" (`fileImporter` for folders) | Default `downloadDirectory`; remembers the last 5 in a menu. |
| Name | text field | Only with a single download. Placeholder is the probed name. Editing sets `explicitName`. |
| Category | pop-up, default Automatic | |
| Connections | pop-up: Adaptive (default), 1, 4, 8, 16, 32, 64, 128, 256 | |
| Start | checkbox "Start immediately" (default on) | Off adds as paused. |

Disclosure "Advanced": Referer, User-Agent, extra headers (name/value rows), Cookie (secure field), Authorization (user name and password, or raw header), SHA-256, speed limit.

Behaviour:

1. As soon as a valid single URL is present, the sheet probes it (debounced 500 ms) and shows name, size, and "Resume supported" or "Resume not supported", or the error. Probing never blocks the Add button.
2. Stream links (`.m3u8`, `.mpd`, or a probe returning a playlist content type) switch the sheet to the media variant (M3, spec/08 section 6).
3. Add is the default button (Return). Cancel is Escape.
4. Duplicates: per spec/04 section 2; the sheet shows "Already in your list" with "Show" and "Download Again".
5. More than 20 URLs: the sheet shows a count and the first 5, not every probe.

---

## 6. Drag, drop, paste, open

| Input | Result |
|---|---|
| Drop or paste one URL | Add sheet, pre-filled. Holding Option at drop adds immediately with defaults. |
| Drop or paste text with several URLs | Add sheet listing all. |
| Drop `.webloc` / `.url` / `.txt` file | URLs extracted. |
| Drop on the Dock icon | Same as window drop. |
| `macdm://add?...` (spec/07 section 7) | Add sheet, or immediate add if the link says so and the setting allows. |
| Services > "Download with MacDM" | Add sheet. |

---

## 7. Remove behaviour

- "Remove" on unfinished jobs: confirmation alert, "Remove 3 downloads? Partial files will be deleted." with a checkbox "Keep partial files". Buttons: Remove (destructive), Cancel.
- "Remove" on completed jobs: removes from the list only, no alert, undoable with Command-Z (the job is restored).
- "Remove and Delete File…": alert naming the file (or "N files"); moves files to the Trash (`NSWorkspace.recycle`), never unlinks directly.
- Undo is registered with the window's `UndoManager` for: remove completed, priority change, category change, reorder.

---

## 8. Details popover

Anchored to the selected row (or the Get Info toolbar item when the row is not visible). Width 380, height by content, scrolls beyond 560.

Sections, top to bottom:

1. **Header**: large file icon, name (editable in place until the download completes), status line.
2. **Progress**: linear bar; "6.6 GB of 10.6 GB (62%)"; speed; time left; "16 connections (adaptive, up to 32)", the ceiling being `settings.adaptiveMaximum`.
3. **Segment map**: a `Canvas` 356 by 28 points representing the whole file. Completed ranges filled with the accent colour, in-progress heads slightly brighter, remaining ranges with the quaternary fill. With mirrors, each source uses a different accent opacity. Tooltip on hover: range and source host. Redraws at 4 Hz at most; static when not running. Accessibility: one element, label "Segment map", value "62 percent complete in 16 segments".
4. **Speed chart**: Swift Charts line, last 60 s, 1 sample per second, y axis in MB/s. Hidden when not running.
5. **Sources**: primary and mirrors, each with host, state dot, share of bytes; buttons "Update Link…" and "Add Mirror…".
6. **Location**: destination path control; "Show in Finder".
7. **Options**: Connections pop-up, speed limit field, priority, category.
8. **Integrity**: SHA-256 field (editable until completion), verification state; for adopted jobs the line from spec/03 section 5.6.
9. **Messages**: warnings and the last error with its detail, selectable text.
10. **Advanced** (disclosure): referer, user agent, header names (values hidden behind "Show"), "Cookie: set" or "not set" (never displayed), created/started/completed dates, job id.

A non-resumable running job shows an inline note "This server does not support resume. Pausing will restart the download."

---

## 9. Import sheet

File > "Import from Download Manager…". Width 560, a grouped form.

1. Title "Import from Download Manager", and under it that other apps' lists are only read and unfinished downloads arrive paused.
2. **Other Apps** (spec/15): each app that was found, with a checkbox and its counts, or why it cannot be read. "Check Again". Below, for torrents, the advice to stop them in the other app before starting them here. Then what will be left out, with reasons.
3. **Hyper Download Manager** (spec/03 section 3), when its data exists: a checkbox with "9 downloads and your settings"; if HyperDM is running, the text from spec/03 and "Check Again"; "Import settings" (on), "Continue partial downloads where possible" (on; disabled while HyperDM runs); the list of downloads with size and planned result (continue from X / start from beginning + reason / skip + reason), open at first.
4. With nothing found: "No download manager or torrent app that MacDM can import from was found on this Mac.", and the names of those it looks for.
5. Buttons: Import (default), Cancel; while other apps are imported, Stop. The sheet does not open by itself: spec/14.
6. After the import: a result for each section. HyperDM's last report stays in Settings > Import.

---

## 10. Settings window

`Settings` scene with `TabView` in the standard preferences style (toolbar tabs with symbols). Every control binds to `Settings` through `AppModel`; changes apply immediately (no Apply button).

| Tab | Symbol | Contents | Milestone |
|---|---|---|---|
| General | `gearshape` | Download folder; duplicate policy; sort into category folders; compact rows; launch at login; show menu bar item; show speed in menu bar; keep running when window closes; remove completed after N days | M1 (launch at login and menu bar in M2) |
| Downloads | `bolt` | Default connections (Adaptive / fixed, fixed 1 to 256); "Most connections when adaptive" (1 to 256, default 32; above 32 a note says that more are opened only where they make the download faster, and that some servers block an address that opens many); adaptive start (slider 1 to 32); simultaneous downloads (stepper, 0 shown as "Unlimited"); total connection budget; User-Agent; timeouts; proxy and bypass list | M1 |
| Speed & Schedule | `calendar.badge.clock` | Global limit; default per-download limit; schedule windows editor (table of rows: days as 7 toggle chips, start, end, enabled); bandwidth windows editor (same plus limit); prevent sleep; pause on Low Data Mode; pause on hotspot | M2 |
| Capture | `link` | Clipboard watching and auto-add; file types to capture (token field); minimum size; browser integration status, port, "Regenerate Token", "Set Up Browser Extension…" (spec/14), "Copy Pairing Token"; allowed and blocked sites | M2 |
| Notifications | `bell` | The four notification settings; "Open Notification Settings…" | M2 |
| After Download | `checkmark.seal` | Verify checksums; auto-extract and what to do with archives; after each; after all; command (text, enabled, "Test"); webhook (URL, enabled, "Test"); extractor status ("7-Zip not installed" with the Homebrew command and a copy button) | M3 |
| Video | `play.rectangle` | ffmpeg path with detected version; preferred height; container | M3 |
| Import | `square.and.arrow.down.on.square` | "Import from Download Manager…", "Show Last HyperDM Report", "Import from Browser…", "Welcome to MacDM…" | M1, M3 |
| Advanced | `wrench.and.screwdriver` | Stall timeout; "Reveal Data Folder"; "Reset Host Profiles"; "Export Diagnostics…" (writes a redacted JSON: versions, settings without secrets, job counts) | M1 |

---

## 11. Status bar

A bottom bar inside the detail column (safe-area inset, bar material):

- Left: "3 active — 7.9 MB/s — 2 hr, 10 min left"; when idle, "No active downloads"; when limited, a tortoise glyph and "limited to 1 MB/s".
- Time left for several downloads (owner, 2026-12-28): wherever a speed of several downloads together is shown (here, a folder's row, the menu bar panel), the time until all of them are done is beside it. It is what is left of those that run or are queued, over the speed of those that run. Paused, waiting and failed downloads do not count; a queued one whose size is not known yet is left out. It is not shown while nothing arrives or the size of one that runs is not known. The status item in the menu bar keeps to the speed: it has no room.
- Right: free space on the default download volume ("412 GB free"); next schedule change when schedules are in use.

---

## 12. Menus and shortcuts

Standard App, Edit, View, Window, Help menus are kept. Added:

**File**

| Item | Shortcut |
|---|---|
| New Download… | Command-N |
| Add from Clipboard | Shift-Command-V |
| New Folder… (tree only, section 3.2.1) | Shift-Command-N |
| Import from Download Manager… (spec/15) | |
| Import from Browser… (spec/14) | |
| Close Window | Command-W |

**Edit**: standard, plus Find (Command-F) focusing search.

**View**

| Item | Shortcut |
|---|---|
| Show/Hide Sidebar | Control-Command-S |
| Sort By ▸ Queue Order, Name, Size, Progress, Speed, Date Added | |
| Columns ▸ (toggles) | |
| All / Active / Queued / Completed / Failed | Command-1 … Command-5 |
| Customize Toolbar… | |

**Download** (mirrors the context menu)

| Item | Shortcut |
|---|---|
| Resume | Command-Return |
| Pause | Command-. |
| Start Now | Option-Command-Return |
| Retry | Command-R |
| Resume All | Shift-Command-Return |
| Pause All | Shift-Command-. |
| Get Info | Command-I |
| Show in Finder | Shift-Command-R |
| Copy Link | Shift-Command-C |
| Rename… / Move To… (section 3.2.1) | |
| Update Link… | |
| Move to Top / Bottom | Option-Command-Up / Down |
| Limit Speed | Command-L |
| Remove | Delete |
| Remove and Delete File… | Command-Delete |

**Help**: "MacDM Help" opens a bundled help page listing shortcuts and features. "Welcome to MacDM…" and "Set Up Browser Extension…" open the windows of spec/14.

---

## 13. Alerts and wording

- Sentence case for body text, title case for menu items and buttons, per Apple's style.
- Errors say what happened and what to do. Examples:

| Code | Message |
|---|---|
| `resourceChanged` | "The file on the server changed. Download it again from the beginning?" |
| `insufficientDiskSpace` | "Not enough space on "Macintosh HD". 10.6 GB needed, 3.2 GB available." |
| `linkExpired` | "This link has expired. Get a new link from the website and choose Update Link." |
| `authenticationRequired` | "The server needs a user name and password." |
| `protocolViolation`, when the server breaks off every time | "The server keeps closing the connection before the file is complete." |
| `stalled` | "No data received for 2 minutes." |
| `sourceMismatch` | "The new link points to a different file (size or version does not match)." |
| `checksumMismatch` | "The file does not match the SHA-256 you provided." |

- Quit with active downloads: "3 downloads are in progress. They will resume when you open MacDM again." Buttons: Quit, Cancel. A checkbox "Don't ask again". If any active job is non-resumable, add: "1 download cannot be resumed and will restart."

---

## 14. Accessibility and quality bar

1. Every toolbar item, table cell, and control has an accessibility label; progress cells expose value as a percentage; the status line is announced on change at most every 10 s.
2. Full keyboard access: Tab order follows sidebar, table, status bar; all sheets operable without a pointer.
3. Works at the smallest window size 720 by 420; default 1000 by 620.
4. No layout shift while numbers update.
5. Honors Reduce Motion (no animated bar shimmer) and Increase Contrast (segment map uses borders).
6. No use of `.glassEffect` on content views. Liquid Glass appears only where the system applies it to standard bars and sidebars.

---

## 15. Acceptance checks

UI checks are done by an agent driving the built app and by XCUITest where practical.

| # | Check |
|---|---|
| U1 | With 5,000 synthetic jobs (debug menu "Load Sample Data"), scrolling is smooth and launch is under 1 s. |
| U2 | Every Download menu item has a matching context-menu item, and its enabled state is correct for each job status. |
| U3 | Column order, widths, visibility, sort, sidebar selection, and window frame survive relaunch. |
| U4 | Add sheet: paste 3 URLs, choose "Mirrors of the first", Add: one job with 2 mirrors. |
| U5 | Drag a completed row to Finder copies the file. Drop a `.webloc` on the Dock icon opens the Add sheet. |
| U6 | Remove completed, then Command-Z restores it. |
| U7 | Details popover segment map matches engine segments for a running job (compare against `macdm-cli` snapshot in a test harness). |
| U8 | VoiceOver reads a running row as: name, size, percent, speed, time left. |
| U9 | Light, dark, increased contrast, reduced transparency screenshots reviewed with no clipped text. |
| U10 | Import sheet shows the three result kinds correctly from a fixture. |

---

## 16. Check for new versions (owner, 2026-12-28)

MacDM is published as releases on GitHub (`Mugambi-Ian/MacDM`). The owner asked for a way to learn
of a newer one. This is the one exception to "no update check" in SPEC.md, and it is narrow.

- **Off by default.** The setting `checkForUpdates` is in Settings > General: "Check for new
  versions automatically", with a line under it that says what is asked and of whom.
- **MacDM > Check for Updates…** asks once, whether the setting is on or off, and tells the
  outcome whatever it is: a newer version, "MacDM is up to date", or that it could not check.
- **Turned on**, MacDM asks 30 seconds after launch and then once every 24 hours, counted across
  launches. A check that got no answer is tried again an hour later. By itself it says nothing
  unless there is a newer version, and it tells each version once.
- **The request** is one `GET https://api.github.com/repos/Mugambi-Ian/MacDM/releases/latest`, with
  no cookies, no cache, no token, and the user agent `MacDM`. Nothing about the owner, the Mac, the
  version in use, or the downloads is sent.
- **The answer** is read for `tag_name` and `html_url` only. A version is one to four numbers
  with dots, with or without a leading `v`; anything else is not a version and is never offered.
- **Nothing is downloaded or installed.** The alert has "View Release", which opens the release
  page in the browser, and "Later". Only a page under
  `https://github.com/Mugambi-Ian/MacDM/releases/` is opened, whatever the answer says.
- With `MACDM_DISABLE_SYSTEM_HOOKS=1`, and in tests, nothing is asked of anybody: the fetcher is
  inert and what the check remembers stays in memory.

Tests: versions compare by number; a foreign page is never opened; nothing is asked until the
setting is on; once a day, each release told once; silent when there is nothing new or no answer;
a check from an earlier launch counts; tests and runs without system hooks ask nobody.

