# WP10 report — menu bar, Dock, notifications, login item

## Built

- `MenuBarExtra` (window style) bound to "Show in menu bar": label states and speed, summary,
  clipboard offer, up to five active downloads, up to three recent ones, controls, footer.
- Notifications through `NotificationCentre` (`UNUserNotificationCenter` when live).
- Dock badge, progress bar, and menu.
- Launch at login through `SMAppService.mainApp`; a login launch closes the main window.
- Notifications settings tab; the three General toggles.
- "Keep running when the window closes" now takes effect.

`DesktopServices` owns all of it and is fed by `AppModel`. `MACDM_DISABLE_SYSTEM_HOOKS=1` (set by
`scripts/run.sh`, implied under unit tests) swaps in inert pasteboard, notification, and login item
objects. The Dock tile stays live.

## Acceptance checks

| Case | State |
|---|---|
| N1 | Unit tests pass for states and for equal width across speeds. Label images were rendered off screen and looked at. The item was not seen in the real menu bar. |
| N6 | Unit test passes. |
| N7 | Unit test passes with no window. No real notification was posted. |
| N8 | Unit test passes against a fake Dock tile. The real tile was not looked at. |
| N9 | Unit tests pass against a fake login item, a built Apple event, and a test window. Real registration and a real login launch were not tried. |

N2 to N5 are in `WP11-report.md`.

## Verified by running

- One launch through `scripts/run.sh`: the main window came up, and the process used 0.1 s of CPU
  in the following 100 s with no downloads.
- The panel, both settings views, and the label images were rendered off screen from a temporary
  test (not kept).

## Not verified

- Anything in the real menu bar: the item, opening the panel, its keys (arrows, Return, Escape,
  Command-O, Command-comma, Command-Q), closing it.
- Real notifications, their permission prompt and buttons; the Dock tile and menu; `SMAppService`.
- Closing and reopening the main window.

## For the integrator

- `NotificationService.extracted(folder:setID:)` (WP22) and `sleepCountdown()`,
  `cancelSleepCountdown()`, `DesktopServices.cancelSleep` (WP23) have no caller yet.
- A completion is held for 5 s so that bursts can be joined. Quitting inside that time drops it, so
  an after-all action that quits or sleeps should call `notifications.flush()` first.
- "Active" on the Dock badge is `QueueSummary.running`; the Dock menu also lists processing jobs.

## Choices and deviations

- "Link Expired" is treated as a failure, so it shows with the window in front.
- A failure outranks downloading in the menu bar symbol.
- "All Downloads Finished" is posted when the last pending job ends as completed or failed and at
  least one completed; pausing the last one posts nothing.
- Edits outside the listed files: one modifier in `Views/MainWindow.swift` (the offer banner),
  one argument in `SettingsView.swift`, `scripts/run.sh`, the launch environment of the two UI test
  files, and new entries in `Localizable.xcstrings`.

No public symbols were added.
