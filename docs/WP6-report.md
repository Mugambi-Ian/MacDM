# WP6 report — main window

## Built

- `AppModel` over an app-side `QueueFacade` that mirrors `QueueController`, plus `probe`.
- `SampleQueue`, an in-memory queue that simulates progress and never touches the network.
- Sidebar, table, toolbar, status bar, menus, context menu, Add sheet, details popover, prompts,
  alerts, help window, placeholder Settings scene, Debug > Load Sample Data, String Catalog.
- Test targets `MacDMTests` (unit) and `MacDMUITests` (smoke), both run by `scripts/test.sh`.

## Wiring the real queue

Add one adapter file that conforms to `QueueFacade` (forwarding `probe` to the engine) and return it,
with the real settings store, from `Model/QueueFactory.swift` with `sample: nil`. System events for
`LiveSystemConditions` are not set up by this package.

## Insertion points

- Feeds section: `Views/Sidebar.swift`, `SidebarItem`.
- Media Add sheet: `AddForm.variant`, currently always `.file`.
- Import sheet: the disabled "Import from HyperDM…" item in `Views/Commands.swift`.
- Settings tabs and menu bar extra: `MacDMApp.swift`; `AppDelegate.hasMenuBarItem`.
- `macdm:` links and Services (WP15): `AppDelegate`.

## Acceptance checks

| Case | State |
|---|---|
| U1 | Partly. 5,000 rows fill the table 1.1 to 1.7 s after process start in a debug build (includes generating them); footprint 119 MB with 3 active. The 1 s target is not shown. Scrolling smoothness not checked. |
| U2 | Pass. UI test for completed, paused, failed; unit test for every status. |
| U3 | Partly. Sidebar selection: UI test. A shown column survived relaunch in a one-off run. Sort, column order and widths, and window frame are stored but were not observed after relaunch. |
| U4 | Pass (UI and unit test). |
| U5 | Partly. Opening a `.webloc` through Launch Services brought up the filled Add sheet (one-off run). Dragging onto the Dock icon and out to Finder not done; unit test checks the dragged types. |
| U6 | Pass (UI and unit test). |
| U7 | Not written: needs the real engine (WP8). |
| U8 | Not checked with VoiceOver. |
| U9 | Not done: no screenshots. |
| U10 | WP7. |

## Verified by running the app (one-off, not kept as tests)

Empty state, menu contents, probe line, invalid-line message, duplicate notice, double-click, Space
and Return, Quick Look opening, row drag reorder, Move to Top and undo, sort by name, remove alert
wording and checkbox, Delete inside the search field, Columns menu, help window, quit alert, Advanced
in the Add sheet.

## Not verified

- How anything looks. Screen capture is not permitted for the shell, and the request for computer
  access to the app got no answer.
- Drops from other apps, drops on a category, Option-drop, paste into the table.
- Update Link, Add Mirror, and custom speed limit sheets; Customize Toolbar.
- Advanced in the details popover; segment map and speed chart contents.
- Moving real files to the Trash (tested with a fake).

## Deviations

- Sidebar selection in user defaults instead of `@SceneStorage`.
- Stream links use the ordinary Add form until WP20.
- With no menu bar item yet, closing the window quits.
- `.webloc` and `.url` reading (at most 1 MB) lives in the app target.
- A unit test target was added beside the UI test target.

## Notes

- The UI tests take over the screen. Two of them failed in one full run while the Mac was in use,
  and passed unchanged on the next runs.
- The accessibility frame of a disclosure triangle is about 20 points left of where it responds to
  clicks. This is in the system control; automated clicks must allow for it.
- `performAccessibilityAudit` reports unlabelled groups inside the system table and split view.
  The unknown role it reported on progress cells and the unlabelled table were changed afterwards;
  the audit was not run again.

Open questions: `docs/questions/WP6.md`. No public symbols were added.
