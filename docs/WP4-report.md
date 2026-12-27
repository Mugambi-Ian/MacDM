# WP4 report — queue (core)

## Built

`MacDMQueue`, in `Packages/MacDMCore/Sources/MacDMQueue/`:

| File | Holds |
|---|---|
| `QueueController.swift` | State, lifecycle, commands. `LiveSystemConditions` stays `fatalError("WP9")`; `keepAnyway` stays `fatalError("WP21")`. |
| `Scheduling.swift` | The algorithm, connection sharing, limits. |
| `Execution.swift` | One run: engine or media downloader, post-processing, stopping, retry. |
| `Commands.swift` | Drafts to jobs, duplicates, edits, Update Link. |
| `State.swift` | Persistence, events, summary. |

For WP9: `blockReason(for:startedByOwner:)` returns nil and `currentLimits()` returns the plain
settings values. `engineHolds` holds jobs the engine paused by itself. WP9 also has to subscribe to
`SystemConditions`, which is stored but not read yet, and fill `nextScheduleChange`.

No new public symbols. No contract changes.

## Acceptance cases

Q1, Q2, Q3, Q4, Q5, Q13, Q14, Q15 pass, each as a test named after it. Q6 to Q12 belong to WP9.

## Choices beyond the letter of the spec

- A cap on total connections also lowers fixed-count policies, not only adaptive ones.
- A job's per-job limit and connection share are set in its `JobRequest` as well as pushed.
- Secret headers in a draft move to the secret store; `Range`, `If-Range`, `Accept-Encoding`, and
  `Host` are dropped.
- `resumeAll` leaves failed jobs failed. Pausing a failed job does something only while its
  automatic retry is pending.
- An unreadable resume sidecar fails the job (`resumeDataInvalid`) instead of starting from zero.
- The part file is deleted only from an absolute path ending in `.macdmpart`, with `unlink`.

## Verified

- `scripts/test.sh`: 18 range server tests and 75 package tests pass, 34 of them in
  `MacDMQueueTests`. No UI test target exists yet.
- `scripts/build.sh`: succeeds with no warnings.

## Not verified

- Everything runs against fakes. Nothing has run with the real engine, stores, media downloader, or
  post-processor, which are stubs in this worktree. The app was not launched.

Open questions: `docs/questions/WP4.md`.
