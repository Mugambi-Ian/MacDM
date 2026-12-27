# WP18 report — HLS

## Built

`MacDMMedia`:

| File | Holds |
|---|---|
| `MediaDownloader.swift` | The `MediaDownloading` implementation and its environment. |
| `MediaRun.swift` | One job: plan, piece pool, retries, progress, pause, merge. Knows no manifest format. |
| `PieceBook.swift` | Which pieces are done, sizes, estimates, segment map. Pure. |
| `MediaPlan.swift` | What a format has to deliver (`ManifestFormat`, `MediaPlan`), limits, safe ids. |
| `MediaDefaults.swift` | Default selection for both formats (3.3 and 4.2). |
| `HLSPlaylist.swift`, `HLSFormat.swift` | Parser; options, plans, and local playlists. |
| `ManifestLoader.swift` | Playlists and keys, each address once per run. |
| `Merger.swift` | ffmpeg arguments, check of local playlists, process handling. |
| `WebVTT.swift`, `WorkingDirectory.swift` | Joining subtitle pieces; files and saved state. |

`MacDMEngine`: `MediaFetching.swift` and one method at the end of `DownloadEngine`, a ranged-fetch
session over the engine's own connections, limits, credentials, and error rules.

`Tools/rangeserver`: options `failfirst=N`, and `swapafter=N&swapwith=NAME` for static files.

## For WP19

Write a `ManifestFormat` (`recognises`, `inspect`, `plan`) and add it to `ManifestFormats.all`. Tracks
that are init plus segments use `Assembly.concatenation(fileExtension:)`; `MediaPlan.container` forces
MKV. The concatenation code has a unit test but no format uses it yet.
`MediaDefaults` already has the DASH sound rule.

## Acceptance cases

V1 to V9, V14, V15, V16 (playlists) pass, each as a test named after it. V10 to V13 and the MPD half
of V16 belong to WP19.

- V9 does not kill a process. One test copies the working folder while pieces arrive and resumes from
  the copy; another damages the folder by hand.
- V4 also covers fragmented MP4, with a clear and with an encrypted initialisation segment.
- V15 checks the arguments, that a playlist with an `http` address fails the merge, and that the
  server saw no request. It does not trace system calls.

## Deviations from the spec

- **Check before the merge.** ffmpeg leaves out a piece it may not open and still exits with 0, so
  local playlists are checked before it starts and its messages are checked afterwards.
- **More ffmpeg arguments**: `-format_whitelist`, `-f`, `-nostats`, `-loglevel warning`.
  `aac_adtstoasc` is given only when the sound is known to be AAC; ffmpeg adds it by itself elsewhere.
- **Subtitles** are joined into one `.vtt` and given to ffmpeg directly, not as a playlist. Encrypted or
  unreadable ones are left out with a warning.
- **Extra files**: `merge.json` in the working folder, and `media/<jobID>.merged.json` until
  post-processing has taken the file. They avoid a new download after a quit during or after the merge.
- **IVs** are always written out in local playlists; the implicit one is the sequence number.
- `EXT-X-DEFINE` playlists are refused as invalid; `EXT-X-GAP` pieces are skipped.
- `segments` in the progress are estimated byte positions, because the segment map draws them
  against the total.
- `.paused` and `.failed` carry counts only; pieces are in `state.json`.

## New symbols

Public: `MediaManifest.estimatedBytes(for:)`. `MediaDefaults.selection` and the rest existed.
Package, in `MacDMEngine`: `DownloadEngine.makeFetchSession(_:)`, `FetchSession`, `FetchConnection`,
`FetchReply`, `FetchFailure` (with `Verdict`), `FetchPace`.

## Not verified

- `SettingsTests.aBindingAppliesAtOnceAndIsSaved` (app unit tests, not part of this package) failed once in
  a full run and passed in three runs of the app tests alone. Not investigated further.
- No real stream or site, and only ffmpeg 8.1.1.
- Pausing when the network is lost, a full disk, and sleep: written, but no test reaches them.
- Media jobs through the real queue, post-processing, and the Add sheet.
- Audio and video may be offset slightly when a stream's separate tracks do not start together.

Open questions: `docs/questions/WP18.md`.
