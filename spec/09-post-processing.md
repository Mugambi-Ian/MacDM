# 09 — Post-processing: Finalise, Verify, Sort, Extract, Actions

Module: `MacDMPost`. Milestones: M1 (sections 1, 3, 4), M3 (sections 2, 5, 6, 7). Builder: Sonnet; Opus reviews sections 5 and 6.

Post-processing runs after the engine reports `.finished`. The job is in status `processing` throughout.

---

## 1. Pipeline

```swift
public protocol PostProcessing: Sendable {
    func run(_ job: Job, partPath: String) -> AsyncStream<PostEvent>   // stage, fraction, warning, done(Job), failed(JobError)
    func cancel(_ id: Job.ID) async
}
```

Stages, in order. A failed stage stops the pipeline; later stages do not run.

| # | Stage | Milestone | Skipped when |
|---|---|---|---|
| 1 | Verify checksum | M3 | no `expectedSHA256`, or `verifyChecksums` off |
| 2 | Finalise (rename part file, metadata) | M1 | never |
| 3 | Sort into category folder | M1 | `sortIntoCategoryFolders` off |
| 4 | Extract | M3 | `autoExtract` off, not an archive, or its set is incomplete |
| 5 | Per-download actions | M3 | none configured |
| 6 | After-all actions | M3 | other jobs still active |

The stage name is shown in the table's secondary line ("Verifying…", "Extracting…").

---

## 2. Verify checksum

1. Stream the part file through `CryptoKit.SHA256` in 1 MiB reads on a utility-priority task; report fraction.
2. Compare lowercase hex with `expectedSHA256`.
3. Match: `verification = .passed`.
4. Mismatch: `verification = .failed(actual:)`; the job fails with `checksumMismatch`. The part file is kept under its `.macdmpart` name. The UI offers "Download Again" and "Keep Anyway" (which finalises the file and sets a warning).
5. Manual "Verify Checksum…" on a completed job: a sheet with a field for the expected value (accepts SHA-256; also computes and displays the file's SHA-256 with a copy button when the field is empty).

Verification of adopted HyperDM downloads without a checksum: spec/03 section 5.6.

---

## 3. Finalise

1. Target name: `job.name` in `job.destinationDirectory`.
2. If the target exists, apply `duplicatePolicy`:

| Policy | Behaviour |
|---|---|
| `number` | `FileName.deduplicated` (spec/02 section 7). |
| `overwrite` | Move the existing file to the Trash, then rename. Never used for captured jobs (spec/07 section 3), nor for jobs a feed added without the owner looking (`JobOrigin.isUnattended`): those get a number instead. |
| `skip` | Keep the existing file; move the new part file to the Trash; job completes with a warning. |
| `ask` | Job waits in `processing` with an alert: Replace, Keep Both, Skip. |

3. `rename(part, target)` (same directory, atomic).
4. Set metadata on the final file:
   - Extended attribute `com.apple.metadata:kMDItemWhereFroms`: binary plist array `[final download URL, referrer]` (the URL without user-info; query strings kept, as Safari does).
   - Quarantine: `URLResourceValues.quarantineProperties` with agent name "MacDM", type `LSQuarantineTypeWebDownload`, data URL and origin URL. This makes Gatekeeper check downloaded apps and disk images, as with a browser.
   - Modification date: the server's `Last-Modified` when known.
5. Notify Finder: `NSWorkspace.shared.noteFileSystemChanged` and a `com.apple.DownloadFileFinished` distributed notification with the path (makes the Downloads stack in the Dock bounce).
6. Set `job.finalPath`, `completedAt`.
7. Delete the resume sidecar and the job's secrets that are no longer needed (cookie and authorization are kept only if the owner later chooses "Download Again"; they are deleted when the job is removed).

---

## 4. Sort into category folders

When on: the destination is `<destinationDirectory>/<Category folder>/` (names in spec/02 section 2), created if needed. Applied before the rename in stage 2 so the file lands directly in place. Jobs whose destination was chosen explicitly in the Add sheet (different from `downloadDirectory`) are not sorted.

Members of an archive set are always kept together in the same folder.

---

## 5. Archives and auto-extract

### 5.1 Archive sets

`ArchiveSet.identify(fileName:) -> (base: String, index: Int, style: Style)?`

| Style | Pattern (case-insensitive) | First index |
|---|---|---|
| `partN.rar` | `^(.+)\.part(\d{1,4})\.rar$` | 1 |
| `rNN` | `^(.+)\.(rar|r\d{2,3})$` where `.rar` is index 0 and `.r00` is index 1 | 0 |
| `7z.NNN` | `^(.+\.7z)\.(\d{3})$` | 1 |
| `zip.NNN` | `^(.+\.zip)\.(\d{3})$` | 1 |
| `zNN` | `^(.+)\.(zip|z\d{2})$` where `.z01` is index 1 and `.zip` is last | 1 |
| generic split | `^(.+)\.(\d{3})$` | 1 (not auto-extracted; needs joining, out of scope) |

`archiveSetID` = SHA-256 of lowercase `destinationDirectory + "/" + base + ":" + style`, first 16 hex characters. Assigned when a job is added or renamed. Single archives have no set id.

The sidebar and table do not group sets visually in version 1, but the details popover shows "Part 3 of a set of 9 in your list".

### 5.2 When a set is ready

A set is extracted when all of these hold:

1. Every job in the list with that `archiveSetID` is `completed`.
2. The indexes present on disk (jobs plus any matching files already in the folder) are contiguous from the style's first index.
3. No job with that set id was added in the last 10 s (debounce for batch adds).

The number of parts cannot be known from names alone. If the extractor reports a missing volume, the set is marked "incomplete — missing part N" and extraction is retried when another member completes. Jobs waiting on their set show "Waiting for other parts" in the secondary line (`processing` is released; the job is `completed`, and extraction is tracked on the set, not the job).

### 5.3 Extractors

Discovered at run time, in this order, same discovery rules as ffmpeg (spec/08 section 5):

| Tool | Install | Used for |
|---|---|---|
| `7zz` (7-Zip) | `brew install sevenzip` | Everything, including RAR, RAR5, multi-volume, passwords. Preferred. |
| `unar` | `brew install unar` | Fallback for everything. |
| `/usr/bin/bsdtar` | built in | zip, tar, tar.gz/bz2/xz/zst, 7z (single volume, no password). Not used for RAR. |
| `/usr/bin/ditto -x -k` | built in | zip, when the archive contains macOS metadata. |

On this Mac only `bsdtar` and `ditto` exist today. Since the owner's current downloads are a multi-part RAR set, the After Download settings tab must show, when `autoExtract` is on and neither `7zz` nor `unar` is found: "Install 7-Zip to extract RAR archives" with the command `brew install sevenzip` and a copy button. MacDM does not run Homebrew and does not bundle any extractor, in keeping with the no-bundled-dependencies rule (SPEC.md section 2).

### 5.4 Extraction procedure

1. Integrity test first: `7zz t -bd -bsp1 -p<password or empty> <first volume>`. A failure marks the set (and for adopted HyperDM jobs, each member's `verification`) as failed and stops.
2. Destination: `<archive folder>/<base>/`, deduplicated if it exists. Extraction happens into `<base>.macdm-extracting/` and is renamed on success.
3. Command: `7zz x -bd -bsp1 -y -aou -snl- -o<dir> -p<password> <first volume>`.
   - `-aou` renames on conflict; nothing is overwritten.
   - `-snl-` refuses to create symbolic links pointing outside the destination.
   - Progress parsed from `-bsp1` percent output.
4. After extraction, walk the output. A link whose resolved real path is outside the destination directory is removed and named in a warning; the files stay (owner, 2026-12-28, section 5.5).
5. Extracted files inherit the quarantine attribute of the archive (set recursively), as Archive Utility does.
6. Passwords: if the test reports a wrong or missing password, a prompt appears ("Password for base") with "Remember for this set" (stores `archivePassword(setID:)`). The password is passed as an argument element (`-p…`), which is visible to other local processes via `ps` for the tool's lifetime; this is documented in the prompt's help text. No shell is involved.
7. `afterExtract`: `.keep` leaves the archives; `.trash` moves all volumes to the Trash after a successful extraction.
8. Free-space check before extracting: require at least the sum of the volumes' sizes free (a lower bound); if less, fail with `insufficientDiskSpace`.
9. Cancelling terminates the tool and removes the `.macdm-extracting` directory.

Manual "Extract" on a completed archive runs the same procedure regardless of `autoExtract`. The test and the unpacking are measured apart (owner, 2026-12-28): while every file of the archive is verified the Progress column shows a bar of its own with "Verifying (1/2)", a percentage and a time left (it only moves until the tool says how far it is); the unpacking is "Extracting (2/2)". The note under the name says the same, and the Time Left column carries the step too ("12 min (1/2)"): the time is that of the step, not of both. The unpacking then has a bar of its own from 0 to 100%, with a speed and a time left in the same columns as a download, worked out from the last steps the tool reported and the size the listing gives. 7-Zip's percentages of opening the archive (command "Open") are not counted as work. While a manual "Extract" runs, the row has a Stop link; Stop asks first (section 5.5). The download stays Completed throughout (owner, 2026-12-28).

---

### 5.5 Nothing that was unpacked is discarded (owner, 2026-12-28)

MacDM never removes files it has unpacked; only the owner does. This replaces every "nothing is kept" rule above.

- An unpacking that finished gets the archive's name whatever the walk found in it. What was found is a warning that names the first file of each kind: links that pointed outside (removed, the only thing that is), files also linked from outside, files that could not be given the quarantine mark, and anything the tool made beside its content folder (left in the working folder, which then stays). With a warning the archive is not moved to the Trash.
- The Finder's `.DS_Store` in the working folder is not an objection: a folder that is looked at gets one.
- An unpacking that did not finish, or whose result is not what the archive says (damaged, out of space, more than listed, checksums wrong, cancelled, MacDM quitting) is kept beside the archive as "name (incomplete)", and the message says so. When nothing was unpacked there is nothing to keep.
- "Stop" on a running extraction asks first: "Stop and Remove" or "Keep Extracting". Only "Stop and Remove" removes what was unpacked.
- When "Extract" starts, what the last attempt said is taken from the download: the row, the details and the warnings show only the new attempt.
- "Extract To…" asks for the folder; the working folder is made there, so a set that does not fit beside the archive can go to another disk. The space check is made for that folder.

## 6. Per-download actions

Global defaults in settings; `Job.postActions` can override per job.

### 6.1 Open / reveal

`afterEachDownload`: `.open` (`NSWorkspace.open`, never for files that are executables, apps, scripts, or disk images — those are revealed instead), `.reveal` (`activateFileViewerSelecting`).

### 6.2 Command

`postCommand`: `{ text: String, enabled: Bool }`.

- Run as `/bin/zsh -c <text>` with these environment variables added; values are never interpolated into the command text:

| Variable | Value |
|---|---|
| `MACDM_FILE` | Absolute path of the final file (or extraction folder for a set) |
| `MACDM_NAME` | File name |
| `MACDM_DIR` | Containing directory |
| `MACDM_SIZE` | Bytes |
| `MACDM_URL` | Primary URL host and path only; query string removed |
| `MACDM_CATEGORY` | Category raw value |
| `MACDM_STATUS` | `completed` or `failed` |
| `MACDM_JOB_ID` | UUID |

- Working directory: `MACDM_DIR`. Timeout 10 minutes, then `SIGTERM`, then `SIGKILL` after 5 s. One command at a time; others queue.
- Exit status and the last 4 KiB of combined output are stored on the job as a warning when non-zero.
- Runs for completed jobs only, unless the owner ticks "Also run when a download fails".
- "Test" in settings runs it with sample values and shows the output.
- Enabling the command for the first time, or after an import set it, shows a confirmation that displays the full command text. Commands imported from HyperDM stay disabled until then (spec/03).
- No cookies, authorization values, or tokens are ever placed in the environment.

### 6.3 Webhook

`webhook`: `{ url (secret), enabled }`. `POST` with `Content-Type: application/json`, 10 s timeout, up to 3 attempts (2 s, 10 s back-off), redirects not followed.

```json
{
  "event": "download.completed",
  "app": "MacDM",
  "job": {
    "id": "…", "name": "file.zip", "size": 123, "category": "archives",
    "path": "/Users/…/file.zip", "host": "example.com",
    "startedAt": "…", "completedAt": "…", "averageBytesPerSecond": 123456,
    "verification": "passed"
  }
}
```

Events: `download.completed`, `download.failed`, `queue.finished`, `archive.extracted`. The payload never contains full URLs, headers, or secrets. `http://` webhook URLs are allowed only for loopback and private addresses; others must be `https`.

---

## 7. After-all actions

Triggered when the queue transitions from "something active" to "nothing running, queued, waiting, or processing", provided at least one job completed since the last trigger and the setting is not `.none`.

| Setting | Behaviour |
|---|---|
| `.quit` | Quit MacDM after 10 s (cancellable banner). |
| `.sleep` | 60 s countdown alert and notification with Cancel; then `pmset sleepnow` via `Process`. |
| `.shutDown` | 60 s countdown with Cancel; then ask System Events to shut down through an Apple event. The first use triggers the system's automation permission prompt; if permission is denied, show how to grant it and fall back to doing nothing. |

Rules:

- The setting resets to `.none` after it fires once (a one-shot), so a later small download does not unexpectedly shut the Mac down. The settings control carries the caption "Applies once, then turns itself off."
- The countdown is the safeguard: clicking Cancel, or adding a new download, aborts it.
- Imported `after_done` values other than `none` are imported as `.none` with a report line, for the same safety reason.

---

## 8. Acceptance tests

| # | Case | Expectation |
|---|---|---|
| P1 | Finalise with each duplicate policy | Table-driven: resulting names and Trash contents as specified. |
| P2 | Finalised file | Has quarantine and where-froms attributes; `mdls` shows the URL; modification date equals `Last-Modified`. |
| P3 | Sort on | File lands in the category folder; an explicit destination is not sorted. |
| P4 | Checksum match / mismatch | `.passed` / job failed, part kept, "Keep Anyway" works. |
| P5 | `ArchiveSet.identify` | Table of at least 40 names across all styles and negatives. |
| P6 | 3-part RAR set fixture (created in the test with `7zz a -v1m`; test skipped with a clear message when `7zz` is absent) | Extracted once after the last part completes; content hash matches. |
| P7 | Set missing part 2 | "Missing part 2"; extracts after part 2 completes. |
| P8 | Password-protected archive | Prompt; correct password extracts; wrong password re-prompts. |
| P9 | Archive with `../evil` entry and with a symlink escaping the folder | Nothing written outside. Refused before unpacking when the listing shows it; a link found afterwards is removed and the rest kept (section 5.5). |
| P10 | Extractor absent | RAR left alone, one warning, settings tab shows the install hint; zip still extracts with `ditto`. |
| P11 | Command with a file name containing spaces, quotes, `$()`, and newlines | Command receives the exact name through `MACDM_FILE`; no injection (a canary file must not be created). |
| P12 | Command exceeding timeout | Terminated; warning recorded. |
| P13 | Webhook | Local test server receives the JSON; no URL query, no secrets; retries on `500`. |
| P14 | After-all sleep with injected system actions | Countdown shown; Cancel aborts; setting resets after firing. |
| P15 | Adding a download during the countdown | Aborts. |
