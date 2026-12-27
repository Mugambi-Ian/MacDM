# WP16 report — Milestone 2 settings tabs

## Built

- **Speed & Schedule** tab: the limit switch, global and per-download limits (KB/s, MB/s), download
  windows, timed speed limits, prevent sleep, Low Data Mode, hotspot and cellular.
- **Capture** tab: server switch, status, port, masked pairing token with Show, Copy and Regenerate
  (confirmed), last seen per browser, cookie note, clipboard watching and auto-add, file types (system
  token field), smallest size, allowed and blocked sites.
- `Model/Settings/`: window rules and edits, input parsing, the `CaptureControlling` seam with the
  adapter over `CaptureServer`, and the Capture tab's model.
- `CaptureBrowserSetupSlot`: placeholder for the browser install view.

No public symbols were added. Nothing outside `Views/Settings`, `Model/Settings`, the unit tests and
these two documents changed.

## Verified

- Unit tests: `ScheduleSettingsTests.swift`, `CaptureSettingsTests.swift`. One of them runs two real
  capture servers on loopback to check the taken-port path.
- Both tabs were rendered off screen from a temporary test (not kept), in dark appearance, and looked
  at. This found window rows wider than the form, which was fixed.
- One launch through `scripts/run.sh`: the process was running after 8 s.

## Not verified

- The Settings window in the running app, and any click or key press in it: tab order, field commits,
  the token field's typing and pasting, the confirmation dialog, the pasteboard write.
- VoiceOver. Labels are set in code but were not listened to.
- Light appearance; a 12-hour clock or a language with a decimal comma on screen.
- A real browser or extension against the tab. The app does not start the server yet.
- UI tests were not run or added.

## Deviations

- No speed limit per category (`questions/WP16.md` item 1).
- "Show Extension Folder" and the install steps belong to the setup view built separately.
- A listener that fails after it has started is still shown as listening: `CaptureServer` does not
  report it.
- The new strings are not added to `Localizable.xcstrings`.
