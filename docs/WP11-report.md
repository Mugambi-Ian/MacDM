# WP11 report — clipboard watching

## Built

`ClipboardRules` (in `MacDMCapture`), `ClipboardWatcher` over a `PasteboardReading` protocol, the
pending offer with its banner, panel row, and notification, and auto-add.

## Risk R2: the detection API in the macOS 26.5 SDK

- Present. `NSPasteboard.detectedPatterns(for:)` (Swift, async, key paths such as
  `\.probableWebURL` and `\.links`), plus `detectedValues(for:)` and `detectedMetadata(for:)`, all
  macOS 15.4. The spec's `detectPatterns(for:)` is the Objective-C
  `detectPatternsForPatterns:completionHandler:`.
- `NSPasteboard.accessBehavior` is present: `.default`, `.ask`, `.alwaysAllow`, `.alwaysDeny`.
  The header says `.default` on the general pasteboard asks on programmatic access.
- Tried on a private, uniquely named pasteboard: web links are detected by both patterns. A magnet
  link without a tracker is detected by neither. One with a tracker matches `links` only because of
  the address inside it. A pasteboard holding only a URL object makes detection throw.

So a magnet link is read only when detection fires, when the pasteboard declares `public.url` (and
no file URL), or when access is `.alwaysAllow`. See `questions/WP11.md`.

## Acceptance checks

| Case | State |
|---|---|
| N2 | Unit test passes (spy pasteboard). |
| N3 | Unit test passes for all four types: no read and no detection. |
| N4 | Not measured with watching on. A `changeCount` call took about 1 µs of CPU on a private pasteboard, which at one call per 0.75 s is far below the limit. |
| N5 | Unit test passes: nothing is submitted or probed before "Download". The app has no other way to request a copied link. |

## Not verified

- The real general pasteboard was never read or watched: detection on it, the privacy prompt, what
  browsers declare when copying a magnet link.
- Whether App Nap slows the 0.75 s timer while the app is hidden.
- The banner inside the real window.

## Choices and deviations

- With several qualifying links in one copy, the offer shows the first ("and N more") and
  "Download" adds all of them.
- `.torrent` paths qualify whatever the extension list says (spec/13).
- Site lists match the host exactly, without regard to case; subdomains are not included.
- Magnet links are offered, but the present queue rejects them and the message is shown. They start
  working when the torrent work packages route `magnet:` drafts.
- "Add from Clipboard" still takes web links only; the Add sheet cannot take magnet links yet.

## Public symbols

None added. `ClipboardRules.qualifying` is implemented.
