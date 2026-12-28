# 03 — HyperDM Import and Partial Adoption

Module: `MacDMImport`. Milestone: M1. Builder: Opus (a mistake here silently corrupts multi-gigabyte files).

MacDM imports HyperDM's jobs and settings once, and tries to continue HyperDM's unfinished downloads from where they stopped. Everything in this file was measured from HyperDM 0.10.9 on this Mac on 2026-12-27. A different HyperDM version may differ; the importer must detect that and fall back safely rather than guess.

Hard rules:

1. MacDM opens HyperDM's files read-only. It never writes, renames, moves, or deletes anything under `~/Library/Application Support/com.HyperDM.HDM/`, nor any HyperDM `.part` or `.meta` file.
2. MacDM never quits, signals, or scripts HyperDM. It asks the owner to quit it.
3. Tests use synthetic fixtures built by a test encoder. The owner's real `state.json`, `.meta`, URLs, and cookies are never copied into the repository.

---

## 1. Source files

| Path | Format | Use |
|---|---|---|
| `~/Library/Application Support/com.HyperDM.HDM/state.json` | JSON | Jobs and settings |
| `~/Library/Application Support/com.HyperDM.HDM/state.lock` | lock file | Presence is not a reliable "running" signal; ignore |
| `~/Library/Application Support/com.HyperDM.HDM/hdm.sock` | Unix socket | Never connect |
| `<dest>/<name>.<hash8>.part` | raw file, preallocated to full size | Partial data |
| `<dest>/<name>.<hash8>.meta` | binary (section 4) | Segment progress |

`<hash8>` is the first 8 lowercase hex characters of SHA-256 of the job's URL string (UTF-8). Verified on all 7 files.

---

## 2. `state.json` top level

```
{
  "jobs":       [ Job ],
  "settings":   { ... 38 keys ... },
  "uploads":    [ ],          // ignored
  "extensions": { "allowed": [ ], "blocked": [ ] },
  "usage":      { ... },      // ignored: telemetry
  "sales":      { ... }       // ignored: paywall state
}
```

### 2.1 Job mapping

| HyperDM key | Type seen | MacDM field | Rule |
|---|---|---|---|
| `id` | string, 36 chars | `id` | Parse as UUID. If not a UUID, generate one and note it. |
| `name` | string | `name` | Sanitise (spec/02 section 7). |
| `url` | string | `sources[0].url` | Must be http or https, else skip the job with a report line. Strip user-info into a Basic authorization secret. |
| `dest` | string (a directory) | `destinationDirectory` | Absolute path. If it does not exist, keep it and add a warning; it is created on start. |
| `size` | integer | `totalBytes` | 0 or negative becomes nil. |
| `status.kind` | `"queued"`, `"running"`, `"paused"` seen | `status` | Section 2.2. |
| `category` | `"archive"` seen | `category` | Section 2.3. |
| `priority` | integer | `priority` | As is. |
| `error` | string, may be empty | `lastError` | Non-empty becomes `JobError(code: "imported", message: text)`. |
| `created_at` | integer, Unix seconds | `createdAt` | Values above 10^12 are treated as milliseconds. |
| `connections` | integer | `connectionPolicy` | If `follows_default` is true: `.adaptive(max: 32)`. Else `.fixed(clamp(n, 1, 32))`. |
| `referer` | string or null | `request.referer` | Empty string becomes nil. |
| `user_agent` | string or null | `request.userAgent` | Kept per job (the server may have issued the link to that agent). |
| `cookie` | string or null | secret `jobCookie(id)` | Sets `hasCookie`. |
| `authorization` | string or null | secret `jobAuthorization(id)` | Sets `hasAuthorization`. |
| `headers` | array (empty in all samples) | `request.headers` | Accept `[["Name","Value"]]`, `[{"name":..,"value":..}]`, or `["Name: Value"]`. Any other shape: skip headers, record in unmapped file. `Cookie` and `Authorization` entries move to secrets. |
| `expected_sha256` | string or null | `expectedSHA256` | Lowercase; must be 64 hex chars, else dropped with a warning. |
| `explicit_name` | bool | `explicitName` | As is. |
| `auto_category` | bool | `autoCategory` | As is. |
| `follows_default` | bool | (used above) | |
| `paused_by_schedule` | bool | none | Ignored; MacDM recomputes. |
| `auto_organized` | bool | none | Ignored. |

`origin` is `.hyperDM(adopted: false)` until adoption succeeds.

### 2.2 Status mapping

Every unfinished imported job arrives **paused**, whatever its HyperDM state. This prevents MacDM from racing HyperDM on the same link and lets the owner decide what to start.

| HyperDM `status.kind` | MacDM |
|---|---|
| `queued`, `running`, `paused` (observed) | `paused` |
| `done`, `completed`, `finished`, `complete` (not observed; plausible) | `completed` if `<dest>/<name>` exists and its size equals `size`; otherwise skipped with a report line |
| `failed`, `error` (not observed; plausible) | `failed`, with `error` text |
| anything else | `paused`, with a warning naming the unknown kind |

Other keys inside `status` (none observed) are recorded in the unmapped file.

### 2.3 Category mapping

| HyperDM | MacDM |
|---|---|
| `archive`, `archives`, `compressed` | archives |
| `video`, `videos` | video |
| `audio`, `music` | music |
| `document`, `documents`, `doc` | documents |
| `image`, `images`, `picture` | images |
| `app`, `apps`, `program`, `programs`, `software` | apps |
| anything else, or when `auto_category` is true and the value is unknown | `Category.classify(fileName:)` |

### 2.4 Settings mapping

| HyperDM key | Value on this Mac | MacDM | Rule |
|---|---|---|---|
| `download_dir` | `~/Downloads` | `downloadDirectory` | As is. |
| `default_connections` | 8 | `adaptiveStart` | Clamp 1...32. Policy stays adaptive. |
| `max_running_jobs` | 3 | `maxRunningJobs` | As is. |
| `global_limit_bps` | 0 | `globalLimit` | As is (bytes per second; verify unit is bytes, see note). |
| `job_limit_bps` | 0 | `defaultJobLimit` | As is. |
| `duplicate` | `number` | `duplicatePolicy` | `number`, `overwrite`, `skip`, `ask`; unknown becomes `.number`. |
| `after_done` | `none` | `afterAllDownloads` | Always imported as `.none`. A non-`none` value is listed in the report so the owner can set it again deliberately (spec/09 section 7). |
| `theme` | `system` | none | Ignored: MacDM follows the system. |
| `density` | `compact` | `compactRows` | `compact` is true; anything else false. |
| `locale` | `en` | none | Ignored. |
| `clipboard_watch` | true | `clipboardWatch` | As is. |
| `connect_timeout_secs` | 15 | `connectTimeout` | Clamp 5...120. |
| `read_idle_timeout_secs` | 30 | `readIdleTimeout` | Clamp 10...600. |
| `user_agent` | `HyperDownloadManager/0.1` | `userAgent` | Not imported when it starts with `HyperDownloadManager/`; MacDM's default is used. Otherwise imported. |
| `proxy` | empty | `proxy` | Password part moves to the secret store. |
| `proxy_bypass` | empty | `proxyBypass` | As is. |
| `organize_subfolders` | false | `sortIntoCategoryFolders` | As is. |
| `auto_extract` | false | `autoExtract` | As is. |
| `post_download_command` | empty | `postCommand.text` | Imported with `enabled = false`. |
| `webhook_url` | empty | `webhook.url` (secret) | Imported with `enabled = false`. |
| `show_complete_dialog` | true | `notifyOnComplete` | As is. |
| `windows_local_time` | true | none | MacDM windows are always local time. If false, add a report warning that window times were UTC in HyperDM. |
| `schedule_windows` | empty | `scheduleWindows` | Shape unknown. If non-empty: write to unmapped file, warn. |
| `bandwidth_windows` | empty | `bandwidthWindows` | Same. |
| `speed_profiles` | empty | none | Same. |
| `rss_feeds` | empty | `feeds` | If entries are strings or objects with a `url`, import the URL only, disabled. Otherwise unmapped. |
| `cloud_storages` | empty | none | Unmapped (feature undecided, spec/11). |
| `p2p_enabled`, `p2p_port`, `p2p_peers` | false, 17877, empty | none | Unmapped. |
| `p2p_pairing_token` | empty | none | Never imported, never written anywhere. |
| `license`, `license_device_id`, `license_device_secret`, `license_device_machine` | null | none | Never read into memory beyond JSON parsing; never written anywhere. |
| `telemetry`, `usage_stats`, `crash_reports` | false, true, true | none | No equivalent exists. |

Note on units: `*_bps` is assumed to be bytes per second. This is an assumption and has not been verified; both limit values are 0 on this Mac, so the import does not exercise it. If a non-zero value is found, the import report must show the imported limit in human units and flag it "unit assumed" so the owner can correct it.

`extensions.allowed` and `extensions.blocked` (both empty) map to `captureAllowedSites` and `captureBlockedSites` when they are arrays of strings.

Any key not in these tables is copied verbatim into `import/hyperdm-unmapped.json` (except keys matching `license*`, `*token*`, `*secret*`, `usage`, `sales`, which are dropped).

---

## 3. Import flow

### 3.1 Trigger

1. The welcome window (spec/14) has a section for HyperDM when HyperDM's `state.json` exists. It replaces the import sheet that used to open at launch, so there is one offer only.
2. File > "Import from Download Manager…" and Settings > Import open the import sheet (spec/05 section 9) at any time. HyperDM is one of the apps in it; the others are in spec/15. A repeat import skips jobs whose `id` or primary URL already exists in MacDM and never overwrites MacDM settings unless the owner ticks "Replace my MacDM settings".

### 3.2 Steps

1. **Detect HyperDM running**: `NSRunningApplication.runningApplications(withBundleIdentifier: "com.hyperdm.hdm")`. If running:
   - Jobs and settings can still be imported (reading `state.json` is safe: read the whole file, and if JSON parsing fails, retry up to 3 times 200 ms apart in case of a concurrent write).
   - Adoption is disabled. The sheet says: "Quit Hyper Download Manager to carry over partial downloads" with a "Check Again" button.
2. **Parse** `state.json` into a lenient intermediate structure (`[String: JSONValue]`), not into strict Codable types. Every field access is optional.
3. **Map** jobs and settings per section 2. Build an `ImportPlan`: for each job, the mapped `Job`, the adoption candidate if any (section 5), and warnings.
4. **Preview**: the sheet lists each job with one of: "Import and continue from X of Y" (adoptable), "Import, start from the beginning" (with reason), "Skip" (with reason). Nothing has been written yet.
5. **Commit** when the owner clicks Import: write secrets, settings, jobs; perform adoptions (section 5.4); write `import/hyperdm-report.json`.
6. **Report**: a summary line per job and totals. Available later from Settings > Import > "Show Last Report".

The commit is all-or-nothing for settings and the job list (prepared in memory, written with the atomic store). Adoption is per job: a failed adoption downgrades that job to "start from the beginning" and never fails the import.

---

## 4. `.meta` binary format

Encoding: Rust `bincode` 1.x defaults — little-endian, fixed-width integers, `u64` length prefixes, `Option` as one tag byte (0 = none, 1 = some). No header, no version field, no checksum.

```
MetaFile {
    url:           String          // u64 length + UTF-8 bytes
    total:         Option<u64>     // tag byte, then u64 if tag == 1
    etag:          Option<String>  // tag byte, then String; includes the quotes
    last_modified: Option<String>  // tag byte, then String; HTTP-date
    dest:          String          // absolute final path: <dest dir>/<name>
    segments:      Vec<Segment>    // u64 count, then count * 24 bytes
}

Segment {                          // 24 bytes
    start:  u64                    // inclusive
    end:    u64                    // exclusive
    cursor: u64                    // absolute offset of the next byte to fetch
}
```

Worked layout of one real file (575 bytes; URL of 188 bytes; 8 segments), with content redacted:

| Offset | Bytes | Meaning |
|---|---|---|
| 0 | 8 | URL length = 188 |
| 8 | 188 | URL |
| 196 | 1 | tag 1 |
| 197 | 8 | total = 10,630,044,057 |
| 205 | 1 | tag 1 |
| 206 | 8 | ETag length = 38 |
| 214 | 38 | ETag, quoted |
| 252 | 1 | tag 1 |
| 253 | 8 | Last-Modified length = 29 |
| 261 | 29 | Last-Modified |
| 290 | 8 | dest length = 77 |
| 298 | 77 | dest path |
| 375 | 8 | segment count = 8 |
| 383 | 192 | 8 segments of 24 bytes |
| 575 | | end of file, no trailing bytes |

Observed properties across all 7 files:

- No bytes left over after the last segment.
- Segments are **not always sorted** in the file (the 32-segment file was out of order, consistent with re-splitting appending new segments). Sort by `start` before validating.
- After sorting: contiguous, first `start` is 0, last `end` equals `total`.
- `start <= cursor <= end` for every segment.
- `url` equals the job's `url`; `total` equals the job's `size`; the `.part` file's size equals `total` (preallocated).
- Segment counts seen: 8 and 32.

### 4.1 Parser requirements

`HyperDMMeta.parse(_ data: Data) throws -> HyperDMMeta` must reject, with a specific error, any of:

| Condition | Error |
|---|---|
| File larger than 1 MiB | `.tooLarge` |
| Any length prefix exceeding the remaining bytes, or above 64 KiB for strings | `.badLength` |
| Option tag not 0 or 1 | `.badTag` |
| String not valid UTF-8 | `.badString` |
| Segment count above 4,096 or `count * 24` not equal to the remaining bytes exactly | `.badSegmentTable` |
| Trailing bytes after the segment table | `.trailingBytes` |
| `total` is none | `.unknownTotal` (not adoptable) |
| After sorting: gaps, overlaps, first start not 0, last end not `total`, or cursor outside `[start, end]` | `.invalidSegments` |

All arithmetic uses checked operations; values above `Int64.max` are rejected.

Any parse error means "format not recognised": the job is imported without adoption. The parser never guesses or repairs.

---

## 5. Adoption

### 5.1 Finding the candidate

For each imported unfinished job:

1. Compute `hash8 = hex(SHA256(url))[0..<8]`.
2. Candidate paths: `<dest>/<name>.<hash8>.part` and `.meta`. Both must exist and be regular files (not symlinks).
3. If not found by name, scan `<dest>` for `*.meta` files (at most 500) and parse each; a file whose `url` equals the job's URL is the candidate. This covers a naming change in another HyperDM version.

### 5.2 Eligibility checks (all must pass)

| # | Check |
|---|---|
| A1 | HyperDM is not running. |
| A2 | `.meta` parses (section 4.1). |
| A3 | `meta.url == job.url` exactly. |
| A4 | `meta.total == job.size`, and the `.part` file size equals `meta.total`. |
| A5 | `meta.dest == <job.dest>/<job.name>` (warning only if different; not disqualifying). |
| A6 | The `.part` and `.meta` modification times are both older than 5 seconds (nothing is still writing). |
| A7 | At least 1 MiB of progress in total (below that, adoption is pointless; start fresh). |
| A8 | The destination volume supports `clonefile` (APFS), or the owner agreed to a full copy (section 5.4). |

### 5.3 Safe cursors

HyperDM writes `.meta` on its own schedule. If it was killed or crashed, a cursor could be ahead of the bytes actually on disk. Unwritten regions of the preallocated file read as zeros. To be safe:

For each segment with `cursor > start`:

1. **Fixed rewind**: `c = max(start, alignDown(cursor - 1 MiB, 4096))`.
2. **Zero-tail walk**: while `c > start` and the 64 KiB block ending at `c` is entirely zero bytes, set `c = max(start, c - 64 KiB)`. Stop after walking back 64 MiB; if still zero at that point, set `c = start` for this segment.
3. The adopted cursor is `c`.

The cost is at most about 1 MiB re-downloaded per segment on clean data. The zero-tail walk can discard legitimately zero data, which only costs bandwidth, never correctness.

### 5.4 Performing the adoption

1. Target path: `<dest>/<name>.macdmpart` (deduplicated if taken).
2. `clonefile(hyperdmPart, target, 0)`. On APFS this is instant and uses no extra space until the files diverge. HyperDM's own file is untouched, so the owner can still go back to HyperDM. A clone takes over the lock of Finder with the permissions; MacDM takes both off its copy, which could otherwise not be written to or deleted (the same for a browser's partial file).
3. If `clonefile` fails with `ENOTSUP` or `EXDEV`: the sheet offers "Copy (needs X free)" with a progress bar, or "Start from the beginning". Never move or hard-link HyperDM's file.
4. Build `ResumeState`: segments with safe cursors, `etag` and `lastModified` from the meta, `adoptedFrom = .hyperDM(metaPath:, adoptedBytes:, date:)`.
5. Save the sidecar. Set `job.origin = .hyperDM(adopted: true)`, `job.receivedBytes` = sum of `(cursor - start)`.

### 5.5 First resume of an adopted job

The engine's normal resume path (spec/01 section 9.3) applies, with two additions:

1. If the meta had a strong ETag, every range request carries `If-Range` with it. A `200` response means the file changed on the server: the engine raises `.resourceChanged`, and the UI explains that the HyperDM progress cannot be used and offers to restart from zero.
2. If the meta had no strong ETag and no `Last-Modified`, adoption is refused at eligibility time with reason "The server gave HyperDM no way to confirm the file is unchanged". Size equality alone is not enough to trust another program's partial data.

### 5.6 Verifying an adopted file

When an adopted job completes:

1. If `expectedSHA256` is set: normal verification (spec/09 section 2).
2. Else if the file is an archive and an extractor is available: run an integrity test (`7zz t` on the file, or on the whole set once all parts exist). Result sets `verification` to `.passed` or `.failed`.
3. Else: `verification = .none` and the details popover shows "Continued from Hyper Download Manager. Not independently verified."

A failed verification on an adopted job offers "Download Again From the Beginning".

---

## 6. Expected result on this Mac

Measured 2026-12-27 with HyperDM still running (values will have moved by import time):

| Job | HyperDM state | Segments | Progress in `.meta` |
|---|---|---|---|
| part01 | running | 32 | 12.8 percent |
| part02 | running | 8 | 4.8 percent |
| part03 | running | 8 | 5.5 percent |
| part04 | paused | 8 | 0.2 percent |
| part07 | queued | 8 | 0.2 percent |
| part08 | queued | 8 | 0.2 percent |
| part09 | queued | 8 | 1.0 percent |
| 2 further queued jobs | queued | no `.part` yet | none |

All 7 have a strong ETag and `Last-Modified`, pass checks A2 to A5, and sit on an APFS volume. Total adoptable data at the time of measurement was roughly 2.6 GB.

The links are on a file host that issues long tokenised URLs. If they have expired by the time the owner resumes, the engine's "Update link" flow (spec/01 section 8.4) keeps the adopted progress as long as the new link serves the same size and ETag.

---

## 7. Import report

`import/hyperdm-report.json`:

```json
{
  "date": "2026-12-27T10:00:00Z",
  "hyperdmVersion": "0.10.9",
  "hyperdmWasRunning": false,
  "settingsImported": 17,
  "settingsSkipped": ["theme", "locale", "..."],
  "jobs": [
    { "id": "…", "name": "…", "result": "adopted", "adoptedBytes": 1360000000, "rewoundBytes": 33554432, "warnings": [] },
    { "id": "…", "name": "…", "result": "imported", "reason": "no partial file" },
    { "id": "…", "name": "…", "result": "skipped", "reason": "url is not http(s)" }
  ],
  "unmappedKeys": ["settings.speed_profiles"]
}
```

The report contains names and sizes but no URLs, cookies, or headers.

---

## 8. Acceptance tests

Fixtures are generated by `HyperDMFixture` (a test-only encoder that writes `state.json`, `.meta`, and sparse `.part` files with known pseudo-random content served by `rangeserver`).

| # | Case | Expectation |
|---|---|---|
| I1 | Encode then parse a meta with 8 sorted segments | Fields equal. |
| I2 | 32 unsorted segments | Parsed, sorted, valid. |
| I3 | Truncated at every byte offset (loop) | Always a thrown error, never a crash or a valid result. |
| I4 | Random byte flips, 10,000 iterations | Never crashes; any accepted result still satisfies all invariants. |
| I5 | Trailing byte appended | `.trailingBytes`. |
| I6 | Gap, overlap, cursor past end, last end not total | `.invalidSegments` each. |
| I7 | `hash8` of a known URL | Matches a precomputed value. |
| I8 | Full adoption: fixture part with real data up to cursors | Job completes; SHA-256 equals the server's; bytes fetched equal total minus adopted plus rewind. |
| I9 | Cursors 8 MiB ahead of real data (zeros beyond) | Zero-tail walk rewinds; final hash correct. |
| I10 | Server ETag differs from meta | `.resourceChanged`; HyperDM fixture files untouched. |
| I11 | HyperDM "running" (stubbed) | Jobs imported, adoption disabled, sheet shows the quit message. |
| I12 | Meta without ETag or Last-Modified | Adoption refused; job imported fresh. |
| I13 | Non-APFS destination (disk image, HFS+ or exFAT) | Copy offered; on decline, imported fresh. |
| I14 | After any import, checksum every HyperDM fixture file | Byte-identical to before; modification times unchanged. |
| I15 | `state.json` with unknown status kind, unknown headers shape, non-empty `speed_profiles` | Import succeeds; warnings and unmapped file written. |
| I16 | `state.json` with licence fields populated | No licence value appears in any MacDM file (grep the Application Support directory). |
| I17 | Repeat import | No duplicate jobs. |
| I18 | Imported `post_download_command` and `webhook_url` | Present but disabled. |
