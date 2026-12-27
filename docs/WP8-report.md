# WP8 report — milestone 1 on the real modules

The app runs on the real queue, engine, stores, importer and post-processor. `SampleQueue` is used only
by tests and `-MacDMSampleData`. Contract changes: `docs/contract-changes.md`.

## Where things are

- `App/MacDM/Model/Live/`: `CoreStack` (one set of stores), `LiveQueue` (launch and quit), `LiveSystemActions`,
  `OwnerPrompts`, `UnavailableMedia`, `Launch` (descriptor limit, instance lock).
- `App/MacDM/Tests/Unit/LiveAppTests.swift`: the end-to-end cases. They run in the app's process, over
  plain `http` on 127.0.0.1, with everything in a temporary folder.

## A defect the wiring exposed

For `http` addresses macOS hands a proxy's `407` to the app and never asks for the password, so a proxy
that needs one failed every plain `http` download. The engine now answers a `407` itself (`ProxyLogin`):
only over `http`, only to addresses that asked, and never to one on the bypass list. Setting the header
for `https` too would have shown the password to the server; there the system's own challenge is used.

## Settings have several writers

`SettingsStoring.update { }` changes what is stored in one step and is the only way to save; `save` is
gone. `AppModel.updateSettings` applies a change to its own copy at once, then to the stored settings, in
order, and takes over the stored result. An import applies HyperDM's values to the settings as they are
at that moment, not as they were at the preview, so the public `ImportPlan.settings` is for display only.
A change made by another writer shows in the app at its next settings change or launch; wiring the feeds
should connect `FeedsModel.feedsDidChange` to refresh the model's copy.

## Decisions

- An imported speed limit stays switched off, and the report says so.
- The import offer returns at each launch, once, until "Don't Ask Again" or a finished import.
- The stalled-retry count is kept in memory only. After a relaunch the job stays failed until Retry.
- Completed downloads that expire leave the list; their files stay.
- A full disk makes a running job wait instead of failing.
- Damaged settings are set aside and the owner is told. Sidecars are kept when the job list was lost.
- Undoing the removal of a job brings it back without its sign-in, which was deleted with it.
- Quitting waits at most 20 seconds for the last save.
- A link from `macdm://` is not contacted before "Check Link" or Add.

## Not available yet

- HLS and DASH links fail with an explanation. The HLS downloader (WP18) exists but is not connected:
  `CoreStack` still builds `UnavailableMedia`. Torrents, feeds and the capture server are not connected either.
- A SHA-256 given with a download is stored but not checked (WP21).
- Archives are not extracted and no password is asked for (WP22).
- Commands, webhook, and after-all actions do nothing (WP23).
- A second instance brings the first to the front, but does not pass on a link it was started with
  (deviation from spec/02 section 4.4).

## Not verified

- UI tests were not run, and no screenshots were taken.
- Performance targets of SPEC section 7.4 were not measured in the app.
- No download has completed in the launched app itself; see the launch note below.
- `https` through a proxy with a password has no automated test; a throwaway program showed that macOS
  asks the session delegate there.
- The real Trash, the keychain, real sleep and wake, and a real HyperDM folder.

## The one launch

`scripts/run.sh` with a temporary data folder holding two queued jobs. The app took the lock, loaded and
saved the list on the real stack, and quit within about half a second of being asked. Both jobs stayed
`waiting`: this Mac's network is in Low Data Mode and `pauseOnConstrainedNetwork` is on by default. It
was not launched a second time.
