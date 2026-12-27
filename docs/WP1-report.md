# WP1 report — engine

## Built

`MacDMEngine` complete, `macdm-cli get` and `resume`, and the tests below.

| File | Holds |
|---|---|
| `DownloadEngine.swift` | The actor: one `JobRunner` per job, the global limit |
| `JobRunner.swift`, `JobState.swift` | One job: prepare, supervise, serve connections, classify errors, checkpoint |
| `Connection.swift` | One `URLSession`; validation of every response before its first byte is written |
| `SegmentMap.swift` | Segments, splits, and the range reserved by a write in progress |
| `AdaptiveController.swift` | Climbing, holds, per-host ceilings, back-off sequence, speed average |
| `TokenBucket.swift` | Limits |
| `Exchange.swift`, `HTTPSupport.swift` | Probe, samples, names, cookies, headers, sessions |
| `PartFile.swift` | Part file and volume checks |

No new public symbols. `EngineEnvironment` gained two internal properties for tests: `freeSpace` and `jitter`.

`rangeserver.py` gained one option, `after=N`: `badrange` and `full200` start after N requests.
Without it the probe already meets the fault, and E9 and E10 never reach a segment request.

## Acceptance cases

E1 to E20 exist as named tests and pass. Every completed download is checked by SHA-256. In most
tests each sidecar is also compared with the part file at the moment it is saved.

- E15 uses a real 20 MB disk image (`hdiutil`, no privileges needed). A second test fills a 40 MB
  image during a download: the job pauses with `diskFull` and later completes.
- E20 in release: 1.05 s, 1.17 s, and 1.70 s for 1 GiB over 16 connections. Debug: about 2.5 s. The
  5 s limit is asserted in release builds only, so `scripts/test.sh` does not gate it.
- E13: every 10 s window was between 0.994 and 1.015 MiB/s for a limit of 1 MiB/s.

## Risks

- **R5.** 3 jobs with 32 connections each, 96 in all: 99 more file descriptors and 3 to 8 MiB more
  memory, given back afterwards. Measured at 1 MiB/s per connection; full speed will buffer more. An
  app started by launchd usually has a soft limit of 256 descriptors, so the app should raise it at
  launch before many jobs run at once. The adaptive maximum need not be lowered.
- **R6.** Blocking the delegate queue does hold the transport back: memory stayed flat against a
  server without a limit. One callback can deliver 2 MB, though, so under a limit the engine writes
  and charges in pieces of 64 KiB. No need for suspend and resume.

## Deviations from the spec

1. `waitsForConnectivity` is false, not true (section 3). With true, a refused connection waits
   without an error, so sections 6.3 and 8.1 could not work. Checked by experiment.
2. Checkpoints use `F_BARRIERFSYNC`, with `fsync` as fallback. It is `fsync` plus a write barrier.
3. Under a limit, data is charged in pieces of 64 KiB (section 7 point 3), see R6.
4. The controller compares the mean of each 3 s window, not the 3 s average, which would still
   contain most of the time before the step.
5. With a single source, a protocol violation is retried with back-off instead of resting the source
   for 60 s; the third in a row is fatal.
6. Refusals that arrive in one burst count as one. A refusal within 2 s of the engine cutting a
   response short is an ordinary error, because the server may still count the old connection.
7. A dead primary does not stop a job that has a working mirror.
8. Samples of mirrors are compared byte for byte, not by hash.

## Added beyond the spec

- **Cut-off streams.** `URLSession` reports a chunked body that was cut off as a success, so a short
  file would have passed as complete. After a stream of unknown length the engine now checks that the
  connection is still usable, which a proper ending leaves it. After three broken endings the job fails
  with `protocolViolation`. A server that says `Connection: close` cannot be checked this way.
- A different strong ETag (or date) on a `206` is `resourceChanged`, for servers that ignore `If-Range`.
- On resume, `If-Range` carries the validator saved with the first bytes, not the newly probed one.
- When a new link offers no validator to compare, 16 KiB of the saved bytes are compared.

## Behaviour other modules should know

- `start` with `resume` nil uses the sidecar in the store if there is one. To start over, delete the
  sidecar first.
- A sidecar that is already complete finishes without any request.
- A cancelled job's stream ends without a last event.
- The job may be started again as soon as its last event arrives.
- A paused unranged download reports 0 bytes received, since nothing of it can be kept.

## Verified by running

- `scripts/test.sh` and `scripts/build.sh`; results are in the hand-over message.
- Thread sanitizer over 37 of the engine tests: no reports.
- `macdm-cli`: Control-C, then `resume`; the hash matched.

## Not verified

- HTTPS, HTTP/2, certificate errors, and real hosts: the range server speaks plain HTTP/1.1 only.
- Proxies: only the settings dictionary is tested, never a download through a proxy.
- A failing `fsync`, a disk pulled out during a download, power loss, sleep and wake.
- A real loss of network; it is simulated with a stub.
- CPU use against SPEC section 7.4.
