# WP9 — questions and the choices made meanwhile

## For the integrator

1. **Wiring.** The real queue should be built with `LiveSystemConditions.observingWorkspace()`
   (WP8, `Model/QueueFactory.swift`). `UnrestrictedConditions` would leave sleep, wake, and volume
   handling dead.
2. **Media checkpoint before sleep.** `MediaDownloading` has no checkpoint call, so only the engine
   is checkpointed. Media pieces already saved are kept either way.
3. **Disk full as a failure.** Holds are lifted for jobs the engine or media downloader *pauses*.
   One that reports a full disk as `.failed` stays failed.

## Chosen, no action needed

4. **`start == end`** is read as 24 hours from that time on each listed day, as the model's comment
   says, not as the calendar day.
