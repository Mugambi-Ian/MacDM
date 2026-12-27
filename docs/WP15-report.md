# WP15 report — URL scheme, Services, App Intents

## Built

- `Model/Capture/MacDMLink.swift`: pure parser for `macdm://show`, `show?id=` and `add?url=…`.
  `MacDMLink.target` is the one address rule, shared with the intents: `http`, `https`, or `magnet`
  with an `xt=urn:` topic; no credentials, spaces, control or invisible characters; 8 KiB per value,
  200 links, 64 KiB per `macdm:` link. Unknown hosts and parameters (cookies and authorization among
  them) are ignored. One bad `url`, `referrer` or `name` rejects the whole link.
- `Model/Capture/CaptureHub.swift`: holds requests until `AppModel.start()` has returned, never
  replaces an open sheet (up to 5 requests wait, repeats dropped), and brings the main window forward.
- `Model/Capture/ServiceProvider.swift`: "Download with MacDM", using `URLExtraction`.
- `Intents/`: Add Download, Pause All, Resume All, Get Active Downloads, and the shortcuts provider.
  The logic is in `IntentActions`, over `AppModel.queue`.

## Edits to shared files

- `AppDelegate.swift`: three added lines (services provider, `modelDidStart`, `open(urls)`).
- `AppModel+Actions.swift`: `AddRequest.name` and `.referrer`. `AddForm.swift`: fills them in.
- `Info.plist`: an empty `NSRequiredContext` in the Services entry, so that it is on by default.
  `project.yml` is unchanged.

## Acceptance cases

| Case | State |
|---|---|
| C15 | Logic passes (`C15_addLinkOnlyOpensTheSheet`): sheet pre-filled, nothing added. End to end from a web page **not run**. |
| C16 | Logic passes (`C16_addDownloadReturnsIdAndName`) against the simulated queue. From Shortcuts **not run**. |

`MACDM_SKIP_UI_TESTS=1 scripts/test.sh`: 18 range server tests, 204 package tests, and 81 app unit
test functions pass. `scripts/build.sh` succeeds with no warnings, and the intent metadata lists the
four intents.

## Not verified

- No `macdm:` link was opened through Launch Services, the Services menu was not used, and Shortcuts
  was not run. So: a cold launch by any of them, the entry appearing in other apps, the folder
  parameter as Shortcuts supplies it, and the Siri phrases.
- Window forwarding (`CaptureHub.showMainWindow`); tests replace it.
- The app was not launched by hand; the unit test host starts it.

## Deviations

- A magnet link passes the parser, but the Add sheet still marks it "Not web links" and the queue
  refuses it until the torrent package. The Services entry finds only web links.
- spec/05 section 6 allows an immediate add from a link; spec/07 forbids it. spec/07 is followed.
- The new strings are not added to `Localizable.xcstrings`.

Open questions: `docs/questions/WP15.md`. No public symbols were added.
