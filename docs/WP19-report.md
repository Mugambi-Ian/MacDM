# WP19 report — DASH

## Built

`MacDMMedia`:

| File | Holds |
|---|---|
| `MPD.swift` | Hardened reading of the manifest: periods, tracks, labels, protection, addresses, durations. |
| `DASHAddressing.swift` | From `SegmentTemplate`, `SegmentTimeline`, `SegmentList`, `SegmentBase` or a bare `BaseURL` to a list of pieces. |
| `DASHFormat.swift` | Options, plans, matching of periods. |

XML is read with `SafeXML` from `MacDMFeeds`, on which `MacDMMedia` now depends.

## Changes outside `MacDMMedia` (both approved in the brief)

1. **`checkpoint()`**. `MacDMModels/Protocols.swift`: `func checkpoint() async` in `MediaDownloading`, and
   an extension whose default does nothing. `MacDMQueue/Conditions.swift`: one call in the
   `.willSleep` case, beside the engine's. Tests: `sleepCheckpointsAndWakeForgivesTheTimeAsleep`,
   `aCheckpointRecordsPiecesAtOnce`.
2. **The real container's extension**. `MacDMQueue/Execution.swift`: `applyContainer(of:to:)`, called in the
   `.finished` case before post-processing. It acts on HLS and DASH jobs only, and only if the part file ends
   in `.mp4` or `.mkv` and the name does not. Tests: `theNameTakesTheContainerOfTheFinishedFile`,
   `anOrdinaryDownloadKeepsItsName`.

Test files of the queue: `Fakes.swift` counts checkpoints, `ConditionFakes.swift` exposes the fake.

## WP18 files changed

| File | Change |
|---|---|
| `MediaPlan.swift` | DASH in `ManifestFormats.all`; `ManifestLoading.facts(about:)`; `TrackPlan.parts` (periods); `PiecePlan.isOptional`. |
| `ManifestLoader.swift` | `facts(about:)`: size and validator of a file, from a request for its first byte. |
| `MediaDefaults.swift` | DASH sound prefers an option marked as default within the language. |
| `MediaRun.swift` | Checkpoint on demand, one save at a time; a calculated last piece may be absent; tracks are joined per period, in steps that a pause or cancel can interrupt; free space is checked before joining. |
| `Merger.swift` | Several periods: each is put together, then the results are joined. Returns the length written. |
| `WorkingDirectory.swift` | Periods in `merge.json`. |
| `WebVTT.swift` | An offset per piece. |
| `MediaDownloader.swift` | `checkpoint()`. |
| `HLSFormat.swift` | `title(_:)` is no longer private. |
| `Package.swift` | The dependency on `MacDMFeeds`. |
| Tests: `Fixtures.swift`, `HLSAcceptanceTests.swift`, `HLSParserTests.swift` | Helpers shared; both ffmpeg suites sit in one serialised parent, `FFmpegTests`; V1 also checks for no warnings. |

## Acceptance cases

V10, V11, V12, V13 and V16 (MPD half) pass, each as a test named after it. V12 and V13 also check that
no piece was requested.

V16 limits the processor time of each manifest to 1 s, not the time on the clock: with several builds
running, the clock went past 1 s on manifests of 36,000 pieces. On a quieter machine reading and
planning one took about 0.4 s in a debug build.

## Behaviour worth knowing

- **Several periods** become one file if every period has a track with the same container, codec family
  and picture size (sound: language, channels, sampling rate). Otherwise only the first
  period is saved, with a warning. If the first period is an advertisement of another
  size, that is what is saved.
- **Protection** counts for the tracks chosen, in every period used. Clear Key is refused, too.
- **Single files** are fetched in ranges of 4 MiB, not by the index. A server without ranges gives the
  whole file as one piece.
- **The last piece** of a `duration` template may be absent (404) if it would last no more than half a second
  and a quarter of a piece. Durations are often rounded up.
- **Subtitles** other than WebVTT files (TTML, or anything inside MP4) are left out with a warning.
- **WebM** tracks are saved as MKV.

## Deviations from the spec

- XLink periods and lists are refused as invalid instead of being fetched.
- Representations that depend on others, and sets with an unknown `EssentialProperty` (trick play, tiles), are not
  offered.

## New symbols

Public: `MediaDownloading.checkpoint()` with its default, `MediaDownloader.checkpoint()`.

## Not verified

- No real stream or site; only fixtures from ffmpeg 8.1.1 and hand-written manifests.
- Real sleep: the tests call `checkpoint()` and send the queue the event.
- A full disk before joining: written, but no test reaches it.
- Media jobs through the real queue and post-processing together.
- Audio and video may be offset slightly when separate tracks do not start together, as in WP18.

Open questions: `docs/questions/WP19.md`.
