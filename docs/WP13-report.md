# WP13 report — Web extension (Chromium)

## Built

- `Extensions/WebExtension/`: MV3 manifest, service worker (`background.js`, logic in
  `lib/background-core.js`), `content.js`, popup, options page, icons. No build step, no
  dependencies. `platform.js` holds the browser differences and detects `chrome.downloads`.
- `tests/`: run by the system `jsc` through `tests/run.sh`, which `scripts/test.sh` now calls.
  `tests/make_icons.py` regenerates the icons.

## Acceptance cases

| Case | State |
|---|---|
| C12 | **Not run.** No browser was opened and the extension was never loaded. |
| C13 | **Not run** end to end. The mocked-API test "bypass key held" passes. |

## Assumed of the server (check against WP12)

- `GET /settings/capture` uses the keys `captureExtensions`, `captureMinimumSize`,
  `captureAllowedSites`, `captureBlockedSites`.
- `GET /jobs?state=active` is an array, or `{ "jobs": [...] }`, of `id`, `name`, `fraction`,
  `speed`, `status`.
- `POST /jobs` may carry `kind: "torrent"` with a `magnet:` URL.

## Choices and deviations

1. A `201` whose `ids` is empty (duplicates only) leaves the download to the browser, so that
   nothing is cancelled that MacDM did not queue.
2. Cookies are those of the job's `url` (not `finalUrl`), the host the app treats as the source.
   A download that needs cookies on a different redirect host may fail in MacDM. Incognito
   downloads send none. A take-over with more than 16 KiB of cookies stays in the browser.
3. Turning on cookie forwarding requests `cookies` and `<all_urls>`: without host access the
   browser returns no cookies.
4. One option beyond spec/07 section 4.2: `detectMedia` (default off), which section 4.1 implies.
5. Where `chrome.downloads` exists and take-over is on, the content script only reports the bypass
   key; link clicks are not intercepted, so the minimum-size rule always applies.
6. The bypass key and "Option held" on a context-menu item are noticed only while the content
   script is registered ("Intercept link clicks"). Chromium gives a menu click no modifiers.
7. A listed site covers its subdomains. An allowed-sites list is satisfied by the page host or the
   download host.
8. Context-menu items work even when the master switch is off or the site is disabled.
9. The popup also lists the page's capturable links where there is no downloads API (section 4.4).
10. Arc reports itself as Chrome in the `browser` field.

## Not verified

- Anything in a real browser: permission prompts, content script registration, the `webRequest`
  listener before `<all_urls>` is granted, the Paste button, `macdm://show` from the popup, badge
  behaviour, and the look of the popup and options pages in light and dark.
- A download started by a form `POST` is handed over as a `GET` of the same URL; the downloads API
  does not show the method.
- If the server takes longer than 1.5 s to answer a `POST` it did accept, both MacDM and the
  browser download the file.

## For the integrator

- The app does not yet bundle or copy the folder (spec/07 section 5.1). When it does, leave out
  `tests/`.
- WP14: remove `downloads` from the manifest; the code then intercepts clicks by default and scans
  for media in the content script. `<all_urls>` still has to be granted before that script runs.

## New public symbols

None (no Swift changes).
