# WP6 — questions and the choices made meanwhile

## Decide

1. **Probing.** The Add sheet shows a live probe, but `QueueController` (spec/04 section 1) has no
   `probe`. The app's `QueueFacade` adds `probe(JobRequest)`; the adapter has to forward it to
   `Downloading.probe`, so it needs the engine as well as the controller.
2. **Queue order and priority.** "Manual queue order (the order jobs will start)" is shown as
   priority first, then `queueIndex` (spec/04 section 2 step 4). A row dragged above a row of higher
   priority therefore stays below it. The alternative is to show `queueIndex` alone.

## Chosen, no action needed

3. **Sidebar selection** is kept in user defaults, not `@SceneStorage`: scene storage is dropped when
   macOS closes windows on quit, and check U3 needs the selection to survive.
4. **Show in Finder** on an unfinished download reveals its destination folder.
