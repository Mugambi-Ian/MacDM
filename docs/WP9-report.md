# WP9 report — schedules, limits, power, network

## Built

In `Packages/MacDMCore/Sources/MacDMQueue/`:

| File | Holds |
|---|---|
| `Schedule.swift` | `Timetable`: what the schedule and bandwidth windows say at a given moment and calendar. |
| `Conditions.swift` | The boundary timer, system events, network debounce and grace, engine holds and their polling, power. |
| `Power.swift` | The sleep-prevention protocol and its `ProcessInfo` form; the injected time source and calendar. |
| `LiveSystemConditions.swift` | `NWPathMonitor`, mounted volumes, free space. Moved out of `QueueController.swift`. |

`blockReason(for:startedByOwner:)`, `currentLimits()`, and `nextScheduleChange` are filled in, and no
`fatalError` for this package is left. In the app, `Model/LiveSystemConditions.swift` adds
`LiveSystemConditions.observingWorkspace()`, fed by the `NSWorkspace`, clock, and time-zone
notifications.

No new public symbols and no contract changes. Tests reach an internal initialiser that takes the
time source, calendar, and sleep assertion.

## Acceptance cases

Q6 to Q12 pass, each as a test named after it (`ConditionTests.swift`). Q9 has two: the skipped hour
and the repeated hour.

## Choices beyond the letter of the spec

- A window with equal start and end runs from that time to the same time next day, so on a
  daylight-saving day it is 23 or 25 hours.
- A disk-full job is queued again only when free space exceeds what is left plus 100 MB **and** is
  more than when it was paused (spec/04 section 2 step 2 and section 6 item 4 together).
- A job the engine paused for the network while the path looks fine is tried again every 30 s.
- A disk error other than "no space", and an engine pause for a missing volume, are lifted only by a
  volume event or by the owner.
- Waking restarts a running 30 s network grace, so time asleep does not count.
- New jobs wait as soon as a lost path has lasted 2 s; running ones after 30 s.
- A missing volume is detected only for paths under `/Volumes`.
- `start()` waits for the first value of `networkUpdates()`, which the protocol says is immediate.

## Verified

- `MACDM_SKIP_UI_TESTS=1 scripts/test.sh`: passes. 18 range server tests, 204 package tests (some
  skipped by their own modules), app build, and app unit tests.
- `scripts/test.sh Queue`: 57 tests, eight runs in a row without a failure.

## Not verified

- The app was not launched, and nothing calls `observingWorkspace()` yet, so the notifications and
  the sleep assertion have not been seen working on the machine. Of the live conditions only volume
  checks, free space, the first network value, and event pass-through are tested.
- No real network loss, unmount, sleep, or full disk. The engine here is a fake.
- UI tests were not run.

Open questions: `docs/questions/WP9.md`.
