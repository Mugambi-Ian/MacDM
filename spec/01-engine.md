# 01 — Download Engine and Turbo

Module: `MacDMEngine`. Milestone: M1. Builder: Opus.

The engine downloads one job at a time per `JobRunner`, over HTTP or HTTPS, using many connections. It knows nothing about queues, UI, or HyperDM. Types named here without definition are in [02-models-and-storage.md](02-models-and-storage.md).

---

## 1. Public interface

```swift
public actor DownloadEngine {
    public init(environment: EngineEnvironment)

    /// Starts or resumes a job. Events end with .finished or .failed or .paused.
    public func start(_ request: JobRequest, resume: ResumeState?) -> AsyncStream<JobEvent>

    public func pause(_ id: Job.ID) async            // graceful: flush, persist, stop
    public func cancel(_ id: Job.ID, deletePartFile: Bool) async
    public func replaceSource(_ id: Job.ID, old: URL, new: URL) async throws  // "Update link"
    public func setLimits(global: Int64?, perJob: [Job.ID: Int64]) async       // bytes/s, nil = none
    public func setConnectionPolicy(_ id: Job.ID, _ policy: ConnectionPolicy) async
    public func snapshot(_ id: Job.ID) async -> JobProgress?
}

public struct EngineEnvironment: Sendable {
    public var resumeStore: ResumeStoring          // spec/02 section 5
    public var secrets: SecretStoring              // spec/02 section 6
    public var hostProfiles: HostProfileStoring    // section 6.4
    public var settings: @Sendable () -> EngineSettings
    public var clock: any Clock<Duration>          // injectable for tests
    public var sessionFactory: SessionFactory      // injectable for tests
}

public enum JobEvent: Sendable {
    case probed(ProbeResult)                 // name, size, range support, validators
    case progress(JobProgress)               // at most 4 per second
    case sourceChanged(SourceStatus)
    case warning(EngineWarning)              // non-fatal, shown in details popover
    case paused(ResumeState)
    case finished(FinishedDownload)          // part file complete and fsynced; not yet renamed
    case failed(EngineError, ResumeState?)
}
```

The engine hands back a complete, fsynced part file in `.finished`. Renaming to the final name, checksum, sorting, and extraction belong to `MacDMPost` (spec/09).

---

## 2. Probe

Before any segment is fetched, each source is probed.

1. Send `GET` with `Range: bytes=0-0`, the job's headers, cookies, referer, and User-Agent. Do not use `HEAD`: many file hosts answer it wrongly.
2. Follow redirects (limit 10). Record every hop. Merge `Set-Cookie` from each hop into the job's cookie jar (section 10). Keep both the original URL and the final URL.
3. Interpret the response:

| Response | Meaning |
|---|---|
| `206` with `Content-Range: bytes 0-0/N` | Ranged. Total size is `N`. |
| `206` with `Content-Range: bytes 0-0/*` | Ranged, unknown total. Treat as not ranged. |
| `200` with `Content-Length: N` | Not ranged. Total `N`. Cancel the body immediately. |
| `200` without length | Not ranged, unknown total. |
| `416` | Empty file (size 0) if `Content-Range: bytes */0`, else error. |
| `401`, `403`, `404`, `410`, `451` | Fatal for this source (section 8). |
| `429`, `503` | Transient; honour `Retry-After`; retry probe up to 5 times. |

4. Record validators: `ETag` (strong only; a `W/` weak tag is stored but never used for `If-Range`) and `Last-Modified`.
5. Derive the file name unless the job has `explicitName == true`:
   1. `Content-Disposition` `filename*` (RFC 5987, percent-decoded, charset honoured), then `filename`.
   2. Last path component of the final URL, percent-decoded.
   3. Last path component of the original URL.
   4. `download`.
   Then sanitise: replace `/` and `:` with `-`, remove control characters and NUL, trim spaces and dots at both ends, cap at 255 UTF-8 bytes preserving the extension. If the result has no extension and `Content-Type` maps to one via `UTType`, append it.
6. Check free space on the destination volume with `volumeAvailableCapacityForImportantUsageKey`. If the total is known and exceeds free space, fail with `.insufficientDiskSpace(needed:available:)` before creating anything.

Probe timeout: `settings.connectTimeout` (default 15 s) to first byte.

---

## 3. Connections

1. Each connection owns its own `URLSession` built from `URLSessionConfiguration.ephemeral`. This is deliberate: one shared session would multiplex every range request over a single HTTP/2 connection, which removes the benefit of parallel connections on servers that limit per-connection speed.
2. Per-session configuration:

| Setting | Value |
|---|---|
| `httpMaximumConnectionsPerHost` | 1 |
| `urlCache` | nil |
| `httpCookieStorage` | nil |
| `httpShouldSetCookies` | false |
| `urlCredentialStorage` | nil |
| `requestCachePolicy` | `.reloadIgnoringLocalAndRemoteCacheData` |
| `timeoutIntervalForRequest` | `settings.readIdleTimeout` (default 30 s) |
| `timeoutIntervalForResource` | 7 days |
| `waitsForConnectivity` | true |
| `connectionProxyDictionary` | from settings if a proxy is set, else system default |
| `httpAdditionalHeaders` | `Accept-Encoding: identity` |

3. `Accept-Encoding: identity` is mandatory on ranged requests. A compressed response would make byte offsets meaningless. A server that compresses anyway is treated as one without ranges and of unknown size: its `Content-Length`, total, and ranges count compressed bytes, while what is saved, counted, and checked against a checksum is the file after decompression. A file that is itself a `.gz` or `.tgz` (by the name in the response) is saved as it is, even if the server calls its compression a `Content-Encoding`. Any other type labelled that way, such as `.svgz`, is saved decompressed, as browsers do.
4. Data arrives through `URLSessionDataDelegate.urlSession(_:dataTask:didReceive:)` on a serial `OperationQueue` owned by the connection. `URLSession.bytes` is not used (too slow per byte).
5. A connection handles one segment at a time. When its segment ends it asks the planner for more work (section 5) and reuses its session.
6. Idle connections with no work are invalidated with `finishTasksAndInvalidate()`.

---

## 4. Segments and the part file

### 4.1 Segment

```swift
public struct Segment: Codable, Sendable, Equatable {
    public var start: Int64     // inclusive
    public var end: Int64       // exclusive
    public var cursor: Int64    // next byte to fetch; start <= cursor <= end
    public var sourceIndex: Int // which source last served it
}
```

Invariants, checked in debug builds after every mutation and always when loading from disk:

- Segments sorted by `start` are contiguous, the first starts at 0, the last ends at `total`.
- `start <= cursor <= end` for each.
- No two segments overlap.

### 4.2 Initial plan

| Condition | Plan |
|---|---|
| Not ranged, or total unknown | One segment `[0, total or Int64.max)`, one connection, no resume. |
| Total under 2 MiB | One segment, one connection. |
| Otherwise | `n = min(initialConnections, total / minInitialSegment)` equal segments, boundaries aligned down to 64 KiB. `minInitialSegment` = 1 MiB. |

`initialConnections` comes from the connection policy: the adaptive start value (section 6) or the fixed count.

### 4.3 Part file

1. Path: `<destination directory>/<final name>.macdmpart`. If that path exists and does not belong to this job (no matching resume sidecar), append ` (n)` before `.macdmpart`.
2. Created with `open(O_RDWR | O_CREAT | O_EXCL, 0644)` then `ftruncate` to the total size when known. On APFS this is sparse and costs no space up front.
3. One file descriptor per job, shared by all connections. Writes use `pwrite(fd, buf, len, offset)`; `pwrite` at disjoint offsets is safe from many threads.
4. A write must loop until all bytes are written or an error occurs. `ENOSPC` and `EDQUOT` produce `.insufficientDiskSpace`; `EIO` produces `.diskError`; both pause the job (not fail) so it can resume after the owner frees space.
5. After each successful `pwrite`, the connection advances `segment.cursor` under the job lock. The cursor never advances before the write returns.

### 4.4 Segment request

For segment `s` on source `u`:

```
GET <u.finalURL or u.originalURL>
Range: bytes=<s.cursor>-<s.end - 1>
If-Range: <strong ETag, else Last-Modified, else header omitted>
Accept-Encoding: identity
+ job headers, cookies, referer, user agent, authorization
```

Response validation, before any byte is written:

| Check | On failure |
|---|---|
| Status is `206` | `200` means the resource changed or `If-Range` failed: raise `.resourceChanged`; a sign-in page in its place: section 8.5. Other codes: section 8. |
| `Content-Range` start equals `s.cursor` | `.protocolViolation`; mark source bad for 60 s. |
| `Content-Range` total equals the job total | `.resourceChanged` for the primary; for a mirror, drop the mirror permanently. |
| `Content-Encoding` absent or `identity` | `.protocolViolation`. |

Bytes received beyond `s.end` (which can shrink while the request is in flight, section 5) are discarded and the task is cancelled.

---

## 5. Dynamic re-splitting

Goal: every connection always has work until the job is nearly done.

When a connection finishes its segment or is newly added:

1. Under the job lock, find the segment with the largest `remaining = end - cursor` that is currently being served or unassigned.
2. Prefer an unassigned segment with `remaining > 0` (left by a failed or retired connection). Take it whole.
3. Otherwise, if the largest `remaining >= 2 * minSplit` (`minSplit` = 4 MiB), split it: `mid = alignDown(cursor + remaining / 2, 64 KiB)`. The victim keeps `[start, mid)`; a new segment `[mid, oldEnd)` with `cursor = mid` is created and assigned to the idle connection. The victim's in-flight request is not restarted; its writer clamps at the new `end` and cancels when it reaches it.
4. Otherwise there is no work: the connection retires.

`minSplit` scales down for slow links: if aggregate speed is under 1 MiB/s, `minSplit` = 1 MiB.

The segment list is unbounded in principle; in practice it stays under 200 entries. Adjacent segments that are both complete are merged when the resume sidecar is written.

---

## 6. Adaptive connection controller

`ConnectionPolicy` is `.adaptive(max: Int)` (default, max 32) or `.fixed(Int)` (1...32).

### 6.1 Measurement

- Aggregate throughput is an exponentially weighted moving average of bytes written, sampled every 250 ms, time constant 3 s.
- A decision window is 3 s. Windows in which the limiter (section 7) was active for more than 20 percent of the time are ignored: the controller must not chase a speed the owner has capped.

### 6.2 Climb

1. Start with `start = hostProfile.bestConnections ?? settings.adaptiveStart` (default 8), clamped to `1...max`.
2. After each window, if not at `max` and not in hold: add 2 connections (4 if current count is under 8). Record throughput before the step.
3. After the next full window, compare. If throughput rose by at least 5 percent, continue climbing. If it rose less than 5 percent, count a miss.
4. After 2 consecutive misses: remove the connections added by the last step, enter hold for 60 s, then try one more climb step. After 3 holds the controller stops climbing for the life of the job.

### 6.3 Back-off

Any of these on a connection opened in the last 10 s, or `429`/`503` on any connection, signals that the server is refusing:

- HTTP `429` or `503`.
- TCP reset or refusal during connect.
- TLS handshake failure after other connections to the same host succeeded.

On refusal: set `ceiling = max(1, active - 2)`, close the refused connections, honour `Retry-After` (cap 120 s), and do not climb above `ceiling` for 5 minutes. Three refusals within 5 minutes fix the ceiling for the life of the job.

### 6.4 Host profile

After a job finishes, store per host (the primary's final host): the connection count at which the best throughput window was observed, and whether refusals happened. File: `host-profiles.json` in Application Support, capped at 500 hosts, least recently used evicted. The next job on that host starts there.

### 6.5 Fixed policy

Opens exactly `n` connections, still subject to back-off (6.3). Never climbs.

---

## 7. Speed limiting

Two token buckets: one global (shared by all jobs), one per job. Either may be absent.

1. Rate is bytes per second; burst capacity is 250 ms worth of tokens, minimum 64 KiB.
2. After a connection writes a chunk of `n` bytes, it calls `limiter.charge(n)`, which returns a delay. If the delay is positive, the connection's delegate queue sleeps for it (through the injected clock). Sleeping the delegate queue applies back-pressure to the transport.
3. A chunk larger than the bucket capacity is charged in full and repaid by a proportionally longer delay; it is not split.
4. Fairness: the global bucket is first come, first served; no per-job weighting in version 1.
5. Accuracy requirement: measured rate within 10 percent of the limit over any 10 s window once steady.
6. Changing a limit takes effect within 500 ms without restarting connections.

"No caps" (decision D5) means: no limit exists unless the owner sets one. There is no hard-coded maximum for speed, job count, file size, or number of jobs in the list.

---

## 8. Errors and retries

### 8.1 Classification

| Class | Examples | Action |
|---|---|---|
| Transient | timeouts, connection lost, DNS failure, `408`, `429`, `500`, `502`, `503`, `504`, TLS errors mid-stream | Retry the segment with back-off. |
| Source-fatal | `401`, `403`, `404`, `410`, `451`, size mismatch on a mirror, protocol violation 3 times | Try re-resolve (8.3) once; then mark the source dead. |
| Job-fatal | all sources dead, `.resourceChanged` on the primary, permission denied writing, destination missing | Fail the job, keep the part file and sidecar. |
| Pausing | disk full, volume unmounted, network unavailable | Pause the job with a reason; auto-resume when the cause clears (spec/04 section 6). |

### 8.2 Back-off

Per connection: 1, 2, 4, 8, 16, 30, 30... seconds, with plus or minus 20 percent jitter. The sequence resets after the connection has written 1 MiB successfully. A segment that failed is returned to the unassigned pool so another connection can take it.

Stall rule: if no connection has written a byte for `settings.stallTimeout` (default 120 s) and every connection is in back-off, the job fails with `.stalled`. Otherwise the job keeps trying indefinitely. While the engine waits because a `Retry-After` asked it to, no stall time passes: the count starts when that wait is over. This holds for 5 such waits without a byte in between, so that a server that only ever refuses still ends in `.stalled`.

A source without ranges starts from the first byte on every try, so what a broken response brought is no progress. After 5 responses that ended before the file did, with the back-off above between them, the job fails: with `.protocolViolation` and the message "The server keeps closing the connection before the file is complete.", or with `.stalled` if the last one fell silent instead.

### 8.3 Re-resolve

Many hosts redirect to a signed URL that expires. When a segment gets `401`, `403`, or `410` on a source whose final URL differs from its original URL, the engine probes the original URL again. If the new probe has the same total and the same strong ETag (or both lack one and `Last-Modified` matches), the source's final URL is replaced and work continues. This is tried at most once per 60 s per source.

### 8.4 Update link

When the original URL itself has expired, the owner pastes a fresh one (`replaceSource`). The engine probes it; it is accepted only if total size matches and validators do not contradict. Progress is kept. On mismatch the call throws `.sourceMismatch` and nothing changes.

The new link then is the job's link: the headers the owner typed and the whole `Referer` go to it, and no longer to the old one (section 10 item 6). Cookies and the sign-in do not move. They belong to the origin (scheme, host, and port; `http` may become `https` on the usual ports) they were given for: a link to another origin is checked without them, and once it is accepted they are deleted from the job and the secret store. A user name and password in the new link are stored as the job's new sign-in.

### 8.5 Resource changed

If the primary reports a different size or fails `If-Range`, the job fails with `.resourceChanged`. The UI offers "Restart from the beginning", which deletes the part file and sidecar after confirmation.

A website whose session has ended often redirects the link to its sign-in page. A `200` of type HTML, of another size than the file, for a file whose type (or, before the first response of a run, whose name) says that it is no web page, is therefore not a changed file: the source has failed as with `403` (re-resolve once, then `.linkExpired`). The part file and the sidecar stay, and nothing of the page is written.

---

## 9. Resume and crash safety

### 9.1 Checkpoint

Every 2 s while a job runs, and on pause, on quit, and before sleep:

1. Under the job lock, copy all segments (`snapshot`).
2. `F_BARRIERFSYNC` on the part file (`fsync` where the file system lacks it): its bytes reach the drive before anything written later. It is not `F_FULLFSYNC`; see spec/02 section 4.1.
3. Write the resume sidecar atomically with `snapshot` (not the current cursors).

Because every byte below each snapshot cursor was written before the `fsync`, the sidecar never claims bytes that are not durable. Cursors on disk can lag reality by up to 2 s of data, which is re-downloaded after a crash. They can never lead it.

### 9.2 ResumeState

```swift
public struct ResumeState: Codable, Sendable {
    public var version: Int                 // 1
    public var jobID: UUID
    public var partPath: String             // absolute
    public var total: Int64?
    public var etag: String?
    public var lastModified: String?
    public var segments: [Segment]
    public var sources: [SourceResume]      // original URL, last final URL, dead flag
    public var adoptedFrom: AdoptionOrigin? // spec/03
    public var updatedAt: Date
}
```

### 9.3 Resuming

1. Load the sidecar. Verify invariants (4.1). Verify the part file exists and its size equals `total`. If either fails, the job cannot resume: report `.resumeDataInvalid` and offer restart.
2. Probe the primary. Require the same total. If both the sidecar and the probe have a strong ETag and they differ, `.resourceChanged`.
3. Continue from the sidecar's cursors. `If-Range` on every request provides the ongoing guarantee.

### 9.4 Not resumable

Jobs on non-ranged sources restart from zero after any interruption. `JobProgress.resumable` is false and the UI shows "This server does not support resume" in the details popover and asks before pausing.

---

## 10. Cookies, authentication, headers

1. The engine keeps one explicit cookie jar per job: name-to-value pairs seeded from the job's `cookie` secret and extended by `Set-Cookie` on probe redirects whose domain matches the request host (simple suffix match on the registrable domain; no public-suffix list in version 1, but a cookie is never sent to a host other than the one that set it or the job's original host).
2. The jar is serialised into one `Cookie` header per request. It is persisted only in the secret store.
3. `Authorization` from the job is sent to the original host only. It is stripped when a redirect changes the host, matching `URLSession` and browser behaviour.
4. URL user-info (`https://user:pass@host/`) is converted to a Basic `Authorization` header and removed from the URL before any logging or storage. This also holds for the address in a redirect: its user-info is used for requests to exactly that address while the job runs, is not sent to any other, and is not stored.
5. HTTP authentication challenges are not answered interactively in version 1: a `401` without stored credentials fails the source with `.authenticationRequired`, and the UI offers to enter a user name and password, stored as a secret.
6. Custom headers from the job are applied last and may override User-Agent and Referer, but never `Range`, `If-Range`, `Accept-Encoding`, or `Host`. They are sent only to the origin (scheme, host, and port; `http` may become `https` on the usual ports) of the job's link (the one it was added for, or the new one after "Update link") and of the mirrors the owner added. A request to any other host, after a redirect or for a stream piece, goes without them, and its `Referer` is reduced to the origin (`https://site.example/`).
7. Server trust: system default evaluation only. No option to ignore certificate errors in version 1.

---

## 11. Mirrors

A job has `sources[0]` (primary) and optional mirrors.

1. Every mirror is probed in parallel with the primary. A mirror is usable only if it is ranged and its total equals the primary's total.
2. Fingerprint check: for each usable mirror, fetch two 16 KiB samples (`[0, 16 KiB)` and the 16 KiB at `alignDown(total / 2, 64 KiB)`) from both primary and mirror and compare SHA-256. Mismatch drops the mirror permanently with a warning event. Files under 1 MiB skip the second sample.
3. Assignment: new connections are given to the source with the highest recent bytes-per-connection, subject to each source's own ceiling (6.3 is tracked per host). At start, connections are spread round-robin.
4. A source with 3 consecutive errors is quarantined for 60 s, then retried with one connection. The primary is never permanently dropped unless job-fatal.
5. `Segment.sourceIndex` records the last source for diagnostics and the segment map colouring.
6. `If-Range` uses each source's own validators; ETags are never compared across hosts.

---

## 12. Concurrency design

| Type | Kind | Protected by |
|---|---|---|
| `DownloadEngine` | actor | actor isolation |
| `JobRunner` | final class, `@unchecked Sendable` | `OSAllocatedUnfairLock<JobState>`: segments, connection table, counters |
| `Connection` | final class, `@unchecked Sendable`, `NSObject` (URLSession delegate) | its serial delegate queue, plus the job lock for shared state |
| `TokenBucket` | final class, `@unchecked Sendable` | its own `OSAllocatedUnfairLock` |
| `AdaptiveController` | struct owned by `JobRunner` state | job lock |

Rules:

- The job lock is never held across a `pwrite`, a sleep, or any `await`.
- Lock order: job lock, then bucket lock. Never the reverse.
- Progress events are produced by a 250 ms timer on the runner, never from the data path.

---

## 13. JobProgress

```swift
public struct JobProgress: Sendable {
    public var jobID: UUID
    public var received: Int64
    public var total: Int64?
    public var bytesPerSecond: Double         // EWMA, 3 s
    public var eta: Duration?                 // nil if unknown or speed is 0
    public var connectionsActive: Int
    public var connectionsTarget: Int
    public var resumable: Bool
    public var segments: [SegmentSnapshot]    // start, end, cursor, state, sourceIndex
    public var sources: [SourceStatus]        // url host, state, bytes, speed
    public var limiterActive: Bool
}
```

ETA is `(total - received) / bytesPerSecond`, shown only after 3 s of data, rounded by the UI.

---

## 14. Acceptance tests

All run against `Tools/rangeserver` on a random loopback port. No test contacts the internet. Each case verifies the output SHA-256 against the server's known content.

| # | Case | Expectation |
|---|---|---|
| E1 | 256 MiB ranged file, adaptive | Completes; hash matches; more than 8 connections were used. |
| E2 | Server without range support | One connection; completes; `resumable == false`. |
| E3 | Unknown length (chunked) | Completes; hash matches. |
| E4 | Pause at about 40 percent, resume | No byte below a persisted cursor is fetched again (server logs ranges); hash matches. |
| E5 | `SIGKILL` the CLI at about 40 percent, resume | Hash matches; re-fetched bytes under 2 s worth. |
| E6 | Server drops every connection after 3 MiB | Completes through retries; hash matches. |
| E7 | Server limits to 4 connections (`503` beyond) | Engine settles at 4 or fewer; no failure; ceiling recorded. |
| E8 | Server changes ETag mid-download | Job fails with `.resourceChanged`; part file kept. |
| E9 | Server returns `200` full body to a range request | No bytes written at wrong offsets; `.resourceChanged`. |
| E10 | Server returns wrong `Content-Range` start | `.protocolViolation`; nothing written for that response. |
| E11 | Two mirrors, one serving different bytes | Bad mirror dropped by fingerprint; hash matches. |
| E12 | Two mirrors, both good, primary throttled | Both used; faster than primary alone. |
| E13 | Global limit 1 MiB/s | Rate within 10 percent over 10 s. |
| E14 | Signed redirect expiring after 5 s | Re-resolve succeeds; hash matches. |
| E15 | Destination volume too small (use a small disk image) | Fails before creating the part file with `.insufficientDiskSpace`. |
| E16 | Re-split | With 1 slow segment and idle connections, the slow segment is split (segment count grows; completion faster than without). |
| E17 | 0-byte file | Completes; empty file. |
| E18 | File name from `Content-Disposition` `filename*=UTF-8''...` | Name decoded correctly; sanitised. |
| E19 | Invariants fuzz | 10,000 random split, advance, fail, reassign operations never violate 4.1. |
| E20 | Throughput | 1 GiB, 16 connections, unthrottled loopback: under 5 s. |
