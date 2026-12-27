# WP0 — questions and the choices made meanwhile

Each entry gives the ambiguity and what the code does now. Items marked **decide** affect behaviour
the owner will see, or need the integrating agent before the named work package starts.

## Decide

1. **Default capture list and numbered volumes.** `captureExtensions` defaults to the listed
   extensions of video, music, archives, and apps plus `pdf`. Numbered volumes (`r00`, `001`, `z01`)
   are patterns, not extensions, so they are not in the list, and a plain list lookup will not capture
   them. Should WP11 to WP13 treat them as captured whenever their archive type is listed?
2. **"Keep Anyway" after a checksum mismatch** (spec/09 section 2) has no legal path: the table in
   spec/02 does not allow `failed` to `processing`. `QueueController.keepAnyway` is declared for WP21;
   it can go failed, queued, running, processing without starting the engine, or the table can gain a
   transition.
3. **`ToolLocator` is shared by WP18 and WP22**, which run in parallel. It is in `MacDMStore`, marked
   WP18. One of the two should be told to build it first.
4. **S10 write time.** Encoding 5,000 small jobs takes about 115 ms in a release build on this Mac;
   decoding takes about 130 ms. S10 asks for under 50 ms to write and under 150 ms to load. Dates and
   key sorting are not the cost. WP2 can keep each job's encoded bytes and re-encode only the
   jobs that changed; the file format allows it.

## Chosen, no action needed

5. **Fakes for the queue.** Spec/04 passes a concrete `DownloadEngine` but wants tests with a fake
   engine. The parameter is `any Downloading`; `DownloadEngine` conforms.
6. **`add` cannot report duplicates** because it returns ids. `submit` returns one `AddOutcome` per
   draft; `add` stays and returns the ids that were added.
7. **Paused with a reason.** Spec/01 section 8.1 wants a reason, but `.paused` carries only the state.
   The engine sends `.warning(.pausing(reason))` immediately before it.
8. **Merging progress.** Spec/08 shows a merging phase but `JobEvent` had no event for it. Added
   `.merging(fraction:)`.
9. **Final URL and `Last-Modified` in post-processing.** `PostProcessing.run` does not receive them.
   They are read from the resume sidecar, which the engine must therefore save before `.finished`,
   for unranged downloads too.
10. **Waiting reason and stage** are runtime state, so they are a separate event, `.activity`.
11. **`Webhook.url`** is a secret, so the settings struct holds `hasURL` in its place.
12. **Settings named elsewhere but missing from spec/02 section 3** were added:
    `removeCompletedAfterDays`, `confirmQuitWhileDownloading`, `offerHyperDMImport`, and
    `PostCommand.runOnFailure`.
13. **`nextScheduleChange`** is a small struct, not a tuple, so that the summary can be compared.
14. **Archive names.** A lone `x.rar` or `x.zip` matches the table in spec/09 section 5.1 although
    single archives have no set id. `identify` follows the table; `setID(fileName:directory:siblings:)`
    returns nil until another volume is present. The closing `.zip` of a `.zNN` set has the index
    `ArchiveSet.lastIndex`.
15. **Text-direction overrides** are removed from file names together with control characters, because
    they can disguise an extension. Joiners inside emoji are kept.
16. **Name limits.** A 255-byte name plus `.macdmpart` would not fit on disk.
    `FileName.partFileName` shortens the name for the part file only.
17. **`x.tar.gz`** deduplicates to `x.tar (1).gz`, the literal reading of spec/02 section 7.
18. **A job without a status** decodes as `paused`, and a feed item without a state as `seen`, so that
    damaged data never starts a download.
19. **`MACDM_HYPERDM_DIR`** works in every build; only `MACDM_DATA_DIR` is limited to debug builds.
    With a data override, the default download folder is `Downloads` inside it.
20. **`chunked=1` on the range server** also disables ranges; a range reply would reveal the length.
21. **UI tests.** The `MacDMUITests` target is not in the WP0 list, so it does not exist yet.
    `scripts/test.sh` runs it once `project.yml` defines it, and says so when it skips.
