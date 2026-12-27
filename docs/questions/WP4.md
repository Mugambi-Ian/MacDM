# WP4 — questions and the choices made meanwhile

Items marked **decide** need the integrating agent or the owner.

## Decide

1. **Checksum mismatch loses the actual hash** (WP21, WP5). `PostEvent.failed` carries only a
   `JobError`, so the queue cannot set `verification = .failed(actual:)` as spec/09 section 2 asks.
   Proposal: `PostEvent.done`-style event carrying the job on failure, or the queue reads the hash
   from `JobError.detail` when the code is `checksumMismatch`. Today `verification` is left alone.
2. **Reordering across priorities.** `move` renumbers `queueIndex` only. Priority still sorts first,
   so dragging a priority 0 job above a priority 1 job changes nothing visible. Should `move` also
   give the moved jobs the target's priority?
3. **Changing the folder of a job with progress.** The part file stays in the old folder and
   finalising renames it into the new one, which fails across volumes. The queue refuses the change
   only while the job is running, processing, or completed. WP5 or WP8 should handle `EXDEV`.
4. **`removeCompletedAfterDays`** (spec/02 section 5) belongs to no work package. Not implemented.
5. **Orphan sidecars older than 30 days** (spec/02 section 4.2). `ResumeStoring` cannot list them,
   so the queue cannot delete them. Likely belongs in the store (WP2).

## Chosen, no action needed unless the engine differs

6. **`Downloading.cancel` and the event stream.** The contract does not say the stream ends after a
   cancel. The queue stops reading it itself, so either behaviour works. After `pause` it does wait
   for the stream to end, as the contract says it will.
7. **Pause that loses the race with completion.** If `.finished` arrives after the owner paused, the
   job stays paused. Resume starts the engine again with the complete sidecar.
8. **Engine-initiated pauses** become `waiting` and are held until the owner resumes. WP9 has to
   clear `engineHolds` when disk space or the network returns.
9. **The automatic retry** of a `stalled` job is kept in memory. Quitting within the 5 minutes
   leaves the job failed.
10. **`updateLink`** does not resume a failed job; the caller does. It throws `jobAlreadyRunning`
    for a job that is still starting, and for a running media job.
