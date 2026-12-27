# WP5 report — finalise and sort

## Built

`MacDMPost`: `PostProcessor.run` and `cancel`, as an ordered list of stages (`Pipeline.swift`), one
type per file. `SortStage` and `FinaliseStage` are complete. `ChecksumStage` (WP21), `ExtractStage`
(WP22), `ActionsStage` and `AfterAllStage` (WP23) are registered, never needed, and empty: fill in
`isNeeded` and `run`. The WP21 to WP23 stubs in `PostProcessor.swift` are unchanged and unreachable
from `run`. No new public symbols.

A later stage should check for cancellation itself. After the file is in place the stream ends with
`.done` even when cancelled. A later stage that throws ends it with `.failed`, which does not carry
the final path; WP22 and WP23 should use warnings where the file must not be lost track of.

Warnings are sent as `.warning` events and are also in the `.done` job's `warnings`.

## Acceptance cases

| Case | State |
|---|---|
| P1 | Pass. |
| P2 | Pass, except that `mdls` itself is not run: temporary folders are not indexed. The test asks `mdimport -t`, Spotlight's importer, for the address instead. |
| P3 | Pass. |

## Verified by running

- `scripts/test.sh`: 18 range server tests and 65 package tests pass, 24 of them in `MacDMPostTests`.
- `scripts/build.sh`: succeeds with no warnings.
- Rename, extended attributes, quarantine properties and modification date are tested on real files.

## Not verified

- The real Trash: tests use a stand-in folder.
- Gatekeeper's prompt for a finalised app or disk image. The quarantine attribute is set, but its
  agent-name field on disk is empty for a command-line process, although the API reports `MacDM`.
- The Finder and Dock notifications, which the app implements.
- Volumes without exclusive rename or extended attributes, and a category folder on another volume.
- Running inside the app: nothing calls the pipeline yet.

Open questions: `docs/questions/WP5.md`.
