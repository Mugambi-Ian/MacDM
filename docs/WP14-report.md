# WP14 report — Safari container

## Built

- `MacDMSafari` app extension (`local.macdm.app.safari`): stub handler, sandbox plus
  network-client entitlements only, embedded in the app.
- `Extensions/SafariContainer/package_extension.py`, run by `scripts/build.sh` before XcodeGen:
  writes `build/generated/WebExtension` (Chromium copy without tests, bundled in the app) and
  `build/generated/Safari` (resources of the app extension).
- `ExtensionInstaller` (copy on launch when newer, browser detection), one added call in
  `AppDelegate`.
- `BrowserIntegrationView`, a view of two form sections.

## R1

See the "R1 result" block in `spec/12-build-test-agents.md` section 3. Open: whether Safari lists
and enables the extension without "Allow Unsigned Extensions".

## Acceptance cases

| Case | State |
|---|---|
| C14 | **Not run.** Safari was not opened, and the capture server (WP12) is not in this branch. |

## Choices and deviations

1. The Safari manifest also moves `<all_urls>` from the optional to the required host permissions:
   click interception is on from the start, so no option would ever ask for the access.
2. The content script is registered only once the extension is allowed on every website (existing
   background logic). Allowing single sites in Safari is not enough.
3. `platform.js` needed no change: without `downloads` it already intercepts clicks by default and
   reports "Safari". In Safari, "Options" cannot give back `<all_urls>`, and the same call would
   leave the `cookies` permission granted after "Send cookies" is turned off; cookies are still not
   read.
4. `safari-web-extension-converter` warns that the manifest keys `type` and `open_in_tab` are not
   supported. `type: module` is kept: the system WebKit loads the background with it and fails
   without it. `open_in_tab` is ignored by Safari.
5. The extension folder is replaced only when the manifest version is higher, so a change to the
   extension needs a version bump in `manifest.json`.
6. `scripts/build.sh` now verifies with `--deep`.

## For the integrator

- Embed `BrowserIntegrationView(model: model, tokens: server)` in the Capture tab's grouped form.
  Until then the view is not shown anywhere. `CaptureServer` already conforms to
  `PairingTokenProviding`.
- New user-facing strings are not in `Localizable.xcstrings`.
- A subfolder added to `Extensions/WebExtension/` must also be listed in `project.yml` under
  `MacDMSafari` (a test fails otherwise).

## Not verified

- Anything in Safari, including fetches from a `safari-web-extension://` page to 127.0.0.1.
- The look of `BrowserIntegrationView`, its buttons, and `showPreferencesForExtension`.
- Browser detection against really installed browsers.

## New public symbols

None.
