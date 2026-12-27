# WP7 report — Settings and import sheet

## Built

- Settings window: the standard `SwiftUI.Settings` scene with nine toolbar tabs. General, Downloads,
  HyperDM, and Advanced are built; Speed & Schedule, Capture, Notifications, After Download, and
  Video are placeholders in `Views/Settings/PlaceholderSettings.swift`.
- Import sheet and report view (`Views/Import/`), driven by `ImportSession` over the
  `HyperDMImporting` protocol. `LiveHyperDMImporter` wraps `HyperDMImporter` and reaches the queue
  only through `QueueFacade`.
- File > Import from HyperDM…, the first-launch offer, and Don't Ask Again.
- WP10 adds launch at login and the menu bar toggles in `MenuBarAndLoginSettings`
  (`Views/Settings/GeneralSettingsView.swift`).

## For the integrator

1. **Wire the real queue and settings store before anyone imports real data.** On `SampleQueue`, an
   import puts the jobs and settings in memory only, while secrets, resume files, cloned part files,
   and the report are written to disk.
2. `SupportServices.make` creates its own secret store and `FileHostProfileStore`. Replace them with
   the instances the engine and queue use, or "Reset Host Profiles" can be undone by the engine's copy.
3. `isFirstLaunch` is read in `MacDMApp.init`. Nothing may write `settings.json` before that.
4. The proxy password is stored under `SecretKey.proxyPassword`, but a search of `MacDMEngine` and
   `MacDMQueue` found nothing that reads it.

## Acceptance cases

| Case | State |
|---|---|
| U10 | Unit test `U10_thePreviewShowsTheThreeResultKinds` passes. Two UI tests in `Tests/UI/ImportSheetTests.swift` compile and were **not run**. The first skips itself while HyperDM is running. |

`MACDM_SKIP_UI_TESTS=1 scripts/test.sh`: 18 range server tests, 180 package tests, and the app unit
tests (58 functions, 72 cases) pass.

## Verified by running

- One launch through `scripts/run.sh` with a made-up `state.json` in a temporary folder: the window
  server listed the main window and a sheet 560 points wide. The sheet's contents were not read back.
- General, Downloads, Advanced, and the preview of the import sheet were rendered off screen from a
  temporary test (not kept) and looked at.

## Not verified

- The Settings window itself (tab bar, size), the HyperDM tab, the result and report views.
- Any click in the running app: folder chooser, field commits on focus loss, Reveal Data Folder,
  the diagnostics save panel, Check Again.
- The keychain store for the proxy password; tests use a fake, development runs use `secrets.json`.
- The full-copy progress bar.
- No real HyperDM data was read and no real import was run.

## Deviations and choices

- A repeat import shows "Replace my MacDM settings" (off) in place of "Import settings"
  (spec/03 section 3.1).
- Finished and failed HyperDM downloads are listed as "Import as completed" and "Import as failed".
- A volume that cannot clone gets a per-download "Copy (needs X free)" box, off by default.
- The offer needs all of: no `settings.json` at launch, a `state.json`, and `offerHyperDMImport`.
  A successful import also turns that setting off.
- With `MACDM_DATA_DIR` set (debug) or under unit tests, and no `MACDM_HYPERDM_DIR`, the importer
  looks in `hyperdm/` inside the data directory, never in HyperDM's real folder.
- A development data directory keeps the proxy password in its own `secrets.json`.
- Proxy, password, User-Agent, and bypass list save when editing ends, not on each keystroke. A proxy
  address with anything after the host is refused.
- Diagnostics list chosen fields only; no paths, addresses, host names, or command text.

## Settings with no effect yet

- "Keep running when the window closes": no menu bar item until WP10, so closing still quits.
- "Remove completed downloads": stored, but no code in the queue acts on it.

No public symbols were added. Nothing in `Packages/` or `project.yml` changed.
