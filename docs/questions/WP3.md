# WP3 — questions and the choices made meanwhile

## Decide

1. **`hyperdmVersion` in the report** is always missing. `state.json` does not hold the version, and
   `ImportEnvironment` has no way to pass it. Proposed: add
   `hyperDMVersion: @Sendable () async -> String?` to `ImportEnvironment`, filled in by the app.
2. **Imported speed limit.** `global_limit_bps` goes to `globalLimit`, but `limitEnabled` is left as it
   is (off by default), because spec/03 does not mention it. A non-zero limit is therefore stored but
   not in force until the owner turns the limit on. Should a non-zero import turn it on?

## Chosen, no action needed

3. **Half-written blocks.** Spec/03 section 5.3 steps back only over 64 KiB blocks that are entirely
   zero. A block that is part data and part missing would be accepted, and up to 64 KiB of zeros would
   stay in the finished file. The zero end of the last block is now given up too, down to a 4 KiB
   boundary, and the check repeats until the byte before the cursor is not zero.
4. **What a repeat import is.** A saved import report, or any job that came from HyperDM. Settings are
   then kept unless `replaceExistingSettings` is on.
5. **Order of the commit.** Spec/03 section 3.2 lists jobs before adoptions, but `JobInserting` ignores
   ids it already has, so an adopted job has to be complete when it is inserted. Order: secrets,
   adoptions, settings, jobs, report. A crash in between can leave a `.macdmpart` without a job.
6. **Unmapped file.** Besides the listed exclusions, keys that look like passwords, cookies, or
   credentials are dropped, and headers of unknown shape are recorded without their text, since the
   file is not a secret store. It and the report have mode 0600.
7. **Two HyperDM jobs with one address**: the second is skipped, as the queue would refuse it as well.
8. **Failed secrets** (for example a locked keychain) fail the whole import, and secrets already
   written are taken back.
9. **Validators.** An `ETag` must be quoted and `Last-Modified` must be a real HTTP date; anything else
   counts as absent, because a malformed condition would leave range requests unprotected.
10. **Folder inside HyperDM's data folder**: never adopted, since the part file would be written there.
