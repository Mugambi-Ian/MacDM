# WP17 report — milestone 2 on the real stack

Contract changes are in `docs/contract-changes.md`; acceptance cases in `docs/M1-report.md` and
`docs/M2-report.md`. Streaming video was dropped from this package and switched off (below).

## Where things are

- `App/MacDM/Model/Live/LiveServices.swift`: the capture server and the feeds; both follow the settings.
- `App/MacDM/Model/Capture/CaptureBridge.swift`: what browsers hand over, on its way to the queue.
- `App/MacDM/Model/Live/InstanceHandoff.swift`: how a second copy passes on what it was opened with.
- `App/MacDM/Tests/Unit/MilestoneTests.swift`: the end-to-end cases.

## Defects found by wiring, all fixed

- An open sheet kept the app from quitting, and so the Mac from shutting down. A browser can open one.
- A feed's own folder was not made when the default download folder did not exist yet; the download failed.
- A file name chosen by the browser was replaced by the last part of the link.
- "Waiting" gave the same reason for Low Data Mode and a hotspot, and none for a disk that is not connected.

## Decisions

- **Already in the list:** the answer names the job and the browser gives up its copy, so a paused or failed
  job is resumed. A failed one gets the browser's newer cookies.
- **Already downloaded:** the browser keeps its download, and the Add sheet offers "Download Again". The
  answer cannot wait for the owner, so choosing it means two copies unless the browser's is cancelled;
  the sheet says so.
- **Taking a request back:** the extension sends an id. When its 1.5 s are over it withdraws the request;
  MacDM drops the job if nothing was received, and otherwise keeps it and the browser's copy is cancelled.
- **Overwrite:** the post-processor already numbered captured files instead; a test proves it.
- **Low Data Mode no longer pauses downloads by default** (spec/02 says it does). It asks apps to do less
  on their own, and a download is what the owner asked for; by default MacDM looked broken there. The
  setting remains. A row or its details say why a download waits, and offer "Start Anyway" when the
  owner's own rule is the reason. Compact rows show it too.
- **Magnet links on the clipboard:** the system does find one with trackers in plain form, because it sees
  their addresses. Without trackers it looks to the system like any other text, passwords included, so
  MacDM reads those only if a URL was declared or access is always allowed. The Capture tab says so. The
  price is a missed offer; the alternative was reading, and perhaps asking about, every copied text.
- **SHA-256:** the fields in the Add sheet and the details are hidden until `Features.verifiesChecksums`
  is set. The post-processor has no flag of its own.
- **Second copy:** it leaves the links in a file in the data folder, which only the owner can read, and
  posts a notification without content. An Apple event would have needed the owner's permission.
- **A listener that fails later** is opened again. If it fails again within a minute the tab says "Not running".
- **Command-R** refreshes while a feed is shown, and is Retry otherwise.

## Streaming video is off

`Features.streamingVideo` is false. A stream link is refused with "Streaming video is not available in this
version." instead of being saved as a playlist file, which would look like a finished download. The Video
tab, media detection in the extension and stream offers from the clipboard are gone. Saved stream jobs
are shown as failed. To turn it on: the switch, `mediaDetection` in the extension's `platform.js`, and
the real `MediaDownloader` in `CoreStack` in place of `UnavailableMedia`. So it is three places, not one.

## Known limits

- The browser tells the extension about form POSTs only with access to all websites, which is an option.
  Without it such a download is still handed over as a GET.
- If the withdrawal gets no answer either, the browser keeps its copy and both may download.
- A torrent or magnet link is still refused by the queue; torrents are wired by a later package.

## Not verified

- Anything in a real browser, Safari, the Services menu, Shortcuts, the real pasteboard, real notifications,
  the login item, real sleep, a real change of network, or a real Low Data Mode network.
- How any of the new views look. No screenshots were taken and the UI tests were not run.
- Reopening a closed window from the menu bar by hand. The wiring is set from the menus, which always exist.

## Launches

Two, with a temporary data folder and port 47893. The second was needed to check the fix for quitting.

1. The app listened, took a capture of 20 MB from a loopback server, and the file's hash was right. A second
   copy started with a `macdm://` link ended by itself and its hand-over file was taken; the link was not
   contacted. Asked to quit with the Add sheet open, the app did not, and was ended with a signal.
2. After a capture that asks for confirmation, the app quit within 0.6 s and closed its port.
