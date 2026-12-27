# WP0 report — skeleton and contracts

## Built

- `Packages/MacDMCore`: nine module targets, `macdm-cli`, one test target per module, and
  `MacDMTestSupport` for tests. No remote dependencies. Swift 6 mode, warnings as errors.
- `MacDMModels`, implemented in full. Every other module declares its public API with
  `fatalError("WPn")` bodies. Index: `docs/contracts.md`.
- `macdm-cli`: argument parsing for the four subcommands; each prints "not implemented (WPn)" and
  exits 1. Bad arguments exit 64.
- `Tools/rangeserver`: every option in spec/12 section 5.1, plus `noetag`, `nolastmodified`, `type`,
  and conditional requests (`304`), which later acceptance cases need.
- The app: `project.yml`, an empty main window, Info.plist, entitlements, generated icon.
- `scripts/build.sh`, `test.sh`, `run.sh`, `make-icon.swift`.

## Acceptance cases

| Case | State |
|---|---|
| S1, S2, S6, S7, S8 | Pass, as tests named after them in `MacDMModelsTests`. |
| P5 (`ArchiveSet.identify`) | Its table is covered here too, under `archiveSet…`; WP22 owns the case. |
| S6, release half | Compiled only in release builds, so `scripts/test.sh` does not run it. Run once by hand in release: passes. |

## Verified by running

- `scripts/test.sh`: 18 range server tests and 42 package tests pass. Eight of the package tests are
  placeholders in modules not built yet.
- `scripts/build.sh`: succeeds with no warnings, signed with the development identity (debug) and
  ad-hoc (release). A deliberate warning in app code makes it fail.
- The debug app was launched through `scripts/run.sh` with a temporary data directory. The window
  server listed one on-screen window of 1000 by 620 points owned by MacDM. It quit normally when asked.
  Nothing was created in the real Application Support folder.
- Range server throughput: 1 GiB over 16 `curl` connections in 0.26 s, so it will not limit case E20.
- The range server passes its self-test on Python 3.14 and on the system's 3.9.

## Not verified

- What the window looks like. Screen capture is not permitted for the build shell, so there is no
  screenshot, and the window's title and contents were not read back.
- `scripts/build.sh --install` was not run.
- The Services entry, URL scheme, and Dock drops are declared in Info.plist but have no code behind
  them until WP15, so choosing them does nothing yet.
- `ManualClock` relies on yielding to let woken tasks run. Tests should wait on a condition such as
  `sleeperCount` before advancing it.

Open questions: `docs/questions/WP0.md`.
