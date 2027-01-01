# 07 — Browser Capture

Module: `MacDMCapture`, plus `Extensions/WebExtension` and `Extensions/SafariContainer`. Milestone: M2. Builders: Opus for the loopback API (security boundary), Sonnet for the extension and the Safari container.

Browsers covered (decision D9): Chrome, Brave, Edge, Arc through one unpacked Manifest V3 extension; Safari through the same extension source packaged as a Safari Web Extension inside MacDM.app. Firefox is out of scope.

---

## 1. Overview

```
Browser extension (service worker)
        |  HTTP to 127.0.0.1:47611, Authorization: Bearer <token>
        v
CaptureServer (NWListener, loopback only)  -->  QueueController.add([JobDraft])
```

Both browsers use the same transport: plain HTTP to the loopback API. Native messaging is not used, because it would need a separately installed host manifest for Chromium and an app-group entitlement for Safari, neither of which fits a locally signed personal build.

---

## 2. Loopback API

Base URL `http://127.0.0.1:<captureAPIPort>/v1`. JSON bodies, UTF-8. All responses carry `Cache-Control: no-store`.

| Method and path | Auth | Purpose |
|---|---|---|
| `GET /ping` | none | `{ "app": "MacDM", "api": 1 }`. Nothing else. Lets the extension detect that MacDM is running. |
| `GET /status` | token | `{ "version": "1.0", "running": 3, "queued": 5, "bytesPerSecond": 8300000 }` |
| `POST /jobs` | token | Add one or more downloads (2.1). |
| `GET /jobs?state=active` | token | Compact list for the extension popup: id, name, fraction, speed, status. Max 20. |
| `POST /jobs/{id}/pause` | token | |
| `POST /jobs/{id}/resume` | token | |
| `GET /settings/capture` | token | `captureExtensions`, `captureMinimumSize`, allowed and blocked sites, so the extension follows the app's settings. |

### 2.1 `POST /jobs`

Request:

```json
{
  "jobs": [
    {
      "url": "https://example.com/file.zip",
      "finalUrl": "https://cdn.example.com/abc/file.zip",
      "filename": "file.zip",
      "referrer": "https://example.com/page",
      "mime": "application/zip",
      "size": 123456789,
      "userAgent": "Mozilla/5.0 …",
      "cookies": "a=1; b=2",
      "headers": [["X-Example", "1"]],
      "kind": "http"
    }
  ],
  "confirm": false,
  "browser": "Chrome"
}
```

- `url` is required; everything else is optional.
- `kind` is `http` (default), `hls`, or `dash`.
- `cookies` is present only when the owner enabled "Send cookies with captured downloads" in the extension options (default off).
- `confirm: true` asks MacDM to show the Add sheet instead of adding silently (used by the context-menu item with Option held, and for lists of more than 10 links).
- Limits: body at most 256 KiB; at most 200 jobs per request; each string at most 8 KiB (cookies 16 KiB).

Response `201`: `{ "ids": ["…"], "duplicates": ["…"] }`. Errors: `400` malformed, `401` missing or wrong token, `403` origin or host rejected, `413` too large, `429` more than 60 requests per minute.

Validation of each job: scheme must be `http` or `https`; hosts that resolve to loopback, link-local, or private ranges are allowed (the owner may download from a NAS) but `file:`, `data:`, `blob:`, and `javascript:` URLs are rejected.

---

### 2.2 A link whose file is here already

Sites hand out links that expire, so the same file comes back under another link. A new link is
not a new download when the list has its file (owner, 2026-12-28): the owner had seven downloads
fail at about 70% on expired links, clicked Download again in the browser, and got an eighth that
began at zero.

**The same file** is a web download (not a torrent, not a stream) with the same file name, compared
without case, and the same size where both the link and the download have one. The name is the
browser's or, in the Add sheet, the server's. A name alone proves nothing, so nothing is kept on its
strength: see below.

| The list has | What happens | The browser is told |
|---|---|---|
| The link itself | As before: the download runs; nothing is added | `duplicates` |
| The file, unfinished and not running | That download takes the new link through Update Link (spec/01 section 8.4), with the cookie the browser gave, keeps what it has, and is resumed if it was paused or had failed. Nothing is asked. | `duplicates` |
| The file, running | Nothing: its link works. It is selected. | `duplicates` |
| The file, finished, and the file is still there | The owner is asked: **"<name>" is already downloaded**, with **Start Over** and **Cancel**. Start Over downloads it again into the folder of the finished one; the file there is stays, and the duplicate policy decides the name. | `completed` |
| The file, finished, and moved or deleted | It is a new download. | `ids` |

- Update Link checks the new link before anything changes: the size, and the validators where
  there are any. If it is another file of the same name, the unfinished download keeps its
  progress and its old link, the new link is added as a download of its own, and the owner is
  told so in an alert.
- If the link cannot be checked (no network, or the download is just starting), nothing changes
  and nothing is added; an alert says that the download keeps its progress.
- Of several unfinished downloads of the file, the one that failed takes the link, then the one
  that has the most. Of several finished ones, the latest is named.
- Several questions are asked one after another, never two at once, and never over the Add sheet.
  A newer link for the same finished file replaces the older one in its question.
- The Add sheet follows the same rules when Add is pressed. "Download Again" skips them.
- The window comes forward whenever a link was taken up this way.

## 3. API security

The loopback port is reachable by every local process and, through the browser, by any web page that tries `fetch("http://127.0.0.1:47611")`. Therefore:

1. **Bind** to `127.0.0.1` and `::1` only. Never `0.0.0.0`. Verified by a test that connects from the machine's LAN address and is refused.
2. **Bearer token**: 32 random bytes from `SecRandomCopyBytes`, base64url, stored in `capture-token` (mode 0600). Required on every endpoint except `/ping`. Compared in constant time. "Regenerate Token" in settings invalidates the old one at once.
3. **Host header** must be exactly `127.0.0.1:<port>`, `localhost:<port>`, or `[::1]:<port>`. Anything else is `403`. This defeats DNS rebinding.
4. **Origin header**: if present, it must start with `chrome-extension://` or `safari-web-extension://`. Requests with an `http://` or `https://` Origin are `403` even with a valid token. Requests without an Origin (command-line tools) are allowed with a valid token.
5. **CORS**: preflight `OPTIONS` is answered only for the two extension origin schemes, echoing that origin; no wildcard. No `Access-Control-Allow-Credentials`.
6. **Methods**: only those listed. `Content-Type` on `POST` must be `application/json` (a "simple" form post from a web page cannot satisfy this without a preflight).
7. **Rate limit**: 60 requests per minute overall; 10 failed-auth responses per minute, after which all requests get `429` for 60 s.
8. **Parser**: a minimal HTTP/1.1 parser with hard limits: request line 8 KiB, 64 headers, header block 16 KiB, body by `Content-Length` only (no chunked), 5 s read timeout, `Connection: close` on every response. Anything unexpected closes the connection.
9. Captured downloads are subject to the same duplicate checks as manual ones. A captured download never overwrites an existing file (the duplicate policy `overwrite` is downgraded to `number` for captured jobs).
10. The token is never logged and never included in diagnostics export.

Pairing: the owner copies the token from Settings > Capture ("Copy Pairing Token") and pastes it into the extension's options page. The options page calls `/status` to confirm and shows "Connected to MacDM 1.0".

---

## 4. The extension

Source: `Extensions/WebExtension/`, plain JavaScript modules, no build step, no dependencies.

```
manifest.json           MV3
background.js           service worker
content.js              link interception and media scan (Safari path; optional on Chromium)
popup.html / popup.js   toolbar popup
options.html / options.js
ui.css                  the look of both pages (4.11)
lib/                    the logic, in parts that tests can run without a browser
icons/
```

### 4.1 Manifest

- `manifest_version: 3`
- Permissions: `downloads` (Chromium only; removed from the Safari build by the packaging script), `contextMenus`, `storage`, `activeTab`, `scripting`, `webRequest` (observation only).
- Optional permission: `cookies` (requested only when the owner turns on cookie forwarding).
- Host permissions: `http://127.0.0.1/*`, the only host that is contacted; optional `<all_urls>` requested when the owner turns on "Intercept link clicks" or media detection.
- No remote code, no external requests other than to the loopback API.

### 4.2 Stored options (`chrome.storage.local`)

| Key | Default | Meaning |
|---|---|---|
| `token` | empty | Pairing token |
| `port` | 47611 | |
| `enabled` | true | Master switch (toolbar popup toggle) |
| `interceptDownloads` | true | Chromium: take over browser downloads |
| `interceptClicks` | false (Chromium), true (Safari) | Content-script link interception |
| `sendCookies` | false | |
| `bypassKey` | `alt` | Holding this key lets the browser handle the download |
| `disabledSites` | [] | Hosts where capture is off |
| `showPageNote` | true | Show a note on the page when a download is sent to MacDM (4.10) |

File types, minimum size, and site lists come from `GET /settings/capture`, cached for 60 s.

Besides the options the extension keeps what it tells the owner (4.9): `recent` in
`chrome.storage.local`, the five latest downloads it sent, and `counts` in `chrome.storage.session`,
which the browser forgets when it quits.

### 4.3 Chromium: taking over downloads

Listener: `chrome.downloads.onDeterminingFilename` (fires with final URL, MIME, size, and suggested name).

Decision, in order; the first "no" leaves the download to the browser:

1. Extension enabled, paired, and `interceptDownloads` on.
2. The bypass key was not held on the triggering click (tracked by the content script when `interceptClicks` is on; otherwise unavailable and skipped).
3. URL scheme is http or https (not `blob:`, `data:`, `file:`).
4. The page host and download host are not in `disabledSites` or `captureBlockedSites`; if `captureAllowedSites` is non-empty, the host is in it.
5. The file extension is in `captureExtensions`.
6. Size is unknown or at least `captureMinimumSize`.
7. `GET /ping` succeeded within the last 5 s (cached), else try once with a 300 ms timeout.

If all pass:

1. `POST /jobs` with url, finalUrl, filename, referrer, mime, size, userAgent (`navigator.userAgent`), and cookies if enabled (`chrome.cookies.getAll({ url })` joined as `name=value; …`).
2. Only on a `201` response: `chrome.downloads.cancel(id)` then `chrome.downloads.erase({ id })`.
3. On any failure or timeout (1.5 s): call the `suggest()` callback unchanged so the browser download proceeds. The owner never loses a download because MacDM was unreachable.

The owner is told of every hand-off in three places: the badge, the popup and the page (4.9, 4.10).

### 4.4 Safari: no downloads API

Safari does not provide `downloads`. Capture works through:

1. **Context menu** (4.5).
2. **Link click interception** in `content.js` (on by default in Safari): a capturing `click` listener on `a[href]`; if the href's path extension is in `captureExtensions`, the bypass key is not held, and MacDM answered a recent ping, call `preventDefault()` and send the link to the background worker, which posts it. Size is unknown at this point, so the minimum-size rule is not applied; the owner can hold the bypass key to let Safari handle a link.
3. **Toolbar popup** listing links and media found on the page (4.6).

### 4.5 Context menus (both browsers)

| Context | Item | Sends |
|---|---|---|
| link | "Download Link with MacDM" | `linkUrl`, page URL as referrer. Works for `magnet:` links too (`kind: "torrent"`; the API accepts the `magnet` scheme for that kind only). |
| image, video, audio | "Download with MacDM" | `srcUrl` |
| selection | "Download Selected Links with MacDM" | every http(s) URL in the selection text and every `a[href]` inside it; `confirm: true` |
| page | "Download All Links with MacDM…" | every link on the page whose extension is in `captureExtensions`; always `confirm: true` |

### 4.6 Media detection (used by M3 streaming video)

- Chromium: `chrome.webRequest.onHeadersReceived` (non-blocking) records, per tab, requests whose URL path ends in `.m3u8` or `.mpd`, or whose content type is `application/vnd.apple.mpegurl`, `application/x-mpegURL`, `application/dash+xml`, or starts with `video/` with a length above 1 MiB. Keep the last 20 per tab; clear on navigation.
- Safari (where `webRequest` in a non-persistent worker is unreliable): `content.js` scans `video` and `source` elements and `performance.getEntriesByType("resource")` names for the same patterns every 3 s while the tab is visible.
- The toolbar badge shows the count, in gray, on that tab, while no download waits to be looked at (4.9). The popup lists each item with host, type, and a "Download" button, which posts with `kind` `hls` or `dash`, the page URL as referrer, and the request's user agent.
- Until M3 ships, playlist items are hidden and only direct `video/*` files are listed.

### 4.7 Popup

Width 340. From the top:

1. The icon, the name, and the connection as a pill with a dot: green "Connected", gray "MacDM is not running", orange "Not paired". Not paired adds a card with a "Pair…" button, which opens the options page.
2. A card with two switches: "Capture downloads" (the master switch) and "Disable on this site", with the host under it.
3. **Downloads**: the five latest downloads this browser profile sent to MacDM, newest first (4.9). The header says how many went to MacDM since the browser was opened ("Downloads · 5") and has "View All", which opens `macdm://show`: the whole list is in the app, not here.
   - A row shows a mark, the name ("12 links" for several sent together), how long ago, and its status, without the site it came from (owner, 2026-12-29): "Sent" (green check), "MacDM is asking you" (orange), "Some were not sent" or "Not sent" (red).
   - A row is a button. It opens `macdm://show?id=<id>` when the row has MacDM's id of the download, else `macdm://show`.
   - A row whose id is among the jobs of `GET /jobs?state=active` shows that job instead of "Sent": "Downloading", "Waiting", "Paused" or "Finishing", the percentage, and a thin bar. This is the one request the popup makes of the app, every 3 s; the app's other downloads are not listed.
   - For its first 10 s the newest row stands out, tinted in the colour of its mark, so that someone who opens the popup right after a click sees at once what became of it.
4. "Media on this page" (4.6) and, where there is no downloads API, "Links on this page" (4.4): name, host, and a "Download" button that becomes "Sent" or "Failed".
5. "Open MacDM" (opens `macdm://show`) and "Options".

A section with nothing in it is not shown. A name that is too long is cut with an ellipsis and whole in the tooltip.

### 4.8 Options page

One column, at most 640 wide: the icon, the name and one line about what the extension does, then cards.

- **Pairing**: the token field with Paste and Test, the port, and the result of the test as a line with a green or red dot.
- **Capture**: the toggles from 4.2, each a row with a switch and its explanation under the label, and the bypass key picker.
- **Feedback**: "Show a note on the page when a download is sent to MacDM" (`showPageNote`).
- **Disabled sites**: the list, one host per line.
- A short explanation of what is sent to MacDM, that nothing leaves the Mac, and what the extension keeps (4.9).

### 4.9 What the owner is told of a hand-off

Every way of sending says what became of it: a download taken over (4.3), a clicked link (4.4), a context-menu item (4.5) and a "Download" button of the popup. A download the browser keeps because no rule captures it is not a hand-off and says nothing.

| Outcome | When | Badge | Row in the popup | Note on the page |
|---|---|---|---|---|
| sent | MacDM has it (`ids` or `duplicates`) | counted | "Sent" | "Downloading" |
| asked | MacDM puts a question first (`confirm`, or `completed`) | counted | "MacDM is asking you" | "MacDM is asking you" |
| partial | some links of a request were left out or refused | the others are counted; "!" | "Some were not sent" | none |
| failed | nothing went to MacDM | "!" | "Not sent" | none |

**Badge.** It shows the number of downloads this browser sent to MacDM that the owner has not looked at yet, white on green: "1", "12", "99+" above 99. Several links sent together add their number. Opening the popup is looking: the popup tells the background, and the count goes. The count is kept in `chrome.storage.session`, so it outlives the service worker and ends with the browser.

- A failure shows "!" on red for 4 s. Then the badge goes back to the count, or to nothing.
- The media count of 4.6 shares the badge. An unseen count wins; a tab's media count, on gray, shows only while nothing is unseen, and comes back when the popup was opened.
- Where a browser has no badge colours the text is shown all the same.

**Rows.** The five latest hand-offs are kept in `chrome.storage.local`, so they are still there after the browser was restarted. A row holds the name, the time, the outcome, the number of links when there were several, and MacDM's id of the download when one download was sent and the answer names exactly one id. The id is put into a `macdm://show` link only if it is a UUID. Never kept: the address, the page's address, cookies.

**Private windows.** Nothing from a private window is counted or kept. There the badge shows "✓" on green for 4 s instead, and the page its note.

### 4.10 The note on the page

A small card at the top right of the tab where the download was sent from: a green check, "Downloading" (owner, 2026-12-29: it says what happens to the file, not where it was sent), and under it the file name, or "12 links" for several. "MacDM is asking you" has an orange mark. It fades in, stays about 3.5 s and fades out. It never takes the focus or a click, is announced as a status, follows light and dark, and does not move under Reduce Motion. Only one is shown at a time, and only by the page itself, not by a frame in it. Off with `showPageNote`.

- It lives in a closed shadow root on an element of its own, is styled with a constructed stylesheet, and sets its words as text. A page's styles or Content-Security-Policy do not reach it, and the page cannot read it.
- The background first asks `content.js` in that tab, where it is registered. If nobody answers, it runs the same function there with `chrome.scripting.executeScript`, which the browser allows on a page the owner just used the extension on (`activeTab`) and on every page once access to all websites was given. If that is refused, nothing happens: the badge and the popup still say it. No permission is asked for the note.
- A taken-over download names no tab. Its note goes to the tab in front, unless only one of the two is private.

### 4.11 Look of the pages

The popup and the options page follow the look of Apple's web pages, without any of Apple's artwork or words: the system font, a light gray page (black in dark mode) with white rounded cards whose rows are parted by hairlines, switches for every on/off choice, blue pill buttons, gray pills for the lesser action, blue text for links, a blue ring on what has the keyboard focus.

- Every switch is the real checkbox, drawn as a switch: it keeps its label, the keyboard and the focus ring.
- Light and dark follow the system. Text contrast is at least 4.5:1 in both; a state is never told by colour alone.
- Motion is short (150 to 250 ms) and off under Reduce Motion.
- One stylesheet, no images beyond the icons, no fonts or anything else from outside, no inline style or script: the content security policy of 4.1 stays as it is.

---

## 5. Installing

### 5.1 Chromium browsers

MacDM bundles the extension folder inside the app (`MacDM.app/Contents/Resources/WebExtension`) and copies it to `~/Library/Application Support/MacDM/WebExtension` on launch when the bundled version is newer (a stable path that survives app rebuilds).

Settings > Capture has "Copy Pairing Token" and "Set Up Browser Extension…", which opens the steps for each browser profile (spec/14 section 4).

MacDM does not automate these steps and does not write into any browser's profile.

Known limitation to state in the UI: Chromium browsers show a "Disable developer mode extensions" reminder for unpacked extensions on some launches.

### 5.2 Safari

`Extensions/SafariContainer` is an app-extension target (`com.apple.Safari.web-extension`) embedded in MacDM.app, whose resources are the same `WebExtension` folder with a Safari-adjusted manifest produced by `scripts/build.sh` (removes `downloads`, sets `interceptClicks` default). The extension's native handler class is a stub; all communication is loopback HTTP from the extension's own scripts. The appex is sandboxed with `com.apple.security.network.client`.

Enabling: Safari > Settings > Extensions > MacDM. The set-up steps have a button that opens Safari's extension settings (`SFSafariApplication.showPreferencesForExtension`).

Signing constraint (risk R1, must be resolved at the start of the Safari work package, before writing code):

- With an ad-hoc signature, Safari lists the extension only while Develop > "Allow Unsigned Extensions" is on, and Safari turns that off every time it quits.
- With an Apple Development certificate from a free personal team in Xcode, the extension may load without that switch. This is unverified.
- The agent must test both on this Mac and record the result in `spec/12` section 3. If only the unsigned route works, the Capture tab must say so plainly: "Safari needs Develop > Allow Unsigned Extensions each time it is opened", and the owner decides whether Safari support is worth it.

---

## 6. Capture settings in the app

Covered in spec/05 section 10 (Capture tab). Additional behaviour:

- Port change restarts the listener; if the port is busy, show "Port 47611 is in use" and keep the old listener.
- "Browser integration" status row per browser: "Connected (last seen 2 minutes ago)" based on the last authenticated request whose `browser` field named it.
- Turning `captureAPIEnabled` off closes the listener; `macdm://`, Services, and Shortcuts still work.

---

## 7. Other capture paths (no extension needed)

### 7.1 URL scheme

Registered in Info.plist (`CFBundleURLTypes`, scheme `macdm`).

| URL | Action |
|---|---|
| `macdm://show` | Bring the main window forward. |
| `macdm://show?id=<uuid>` | Select that job. |
| `macdm://add?url=<percent-encoded URL>[&url=…][&referrer=…][&name=…]` | Open the Add sheet pre-filled. Never adds silently, because any web page can invoke a URL scheme. |

Cookies and authorization are not accepted through the URL scheme.

### 7.2 Services menu

`NSServices` entry "Download with MacDM", accepting `public.url` and `public.plain-text`. Appears in any app's Services menu and context menu for selected links or text. Opens the Add sheet.

### 7.3 Shortcuts (App Intents)

| Intent | Parameters | Result |
|---|---|---|
| Add Download | URL, optional folder, optional "start paused" | Job id, name |
| Pause All Downloads | | |
| Resume All Downloads | | |
| Get Active Downloads | | List of name, fraction, speed |

Intents call `AppModel`; when the app is not running, the system launches it in the background.

---

## 8. Acceptance tests

Server tests use raw sockets against `CaptureServer` on a random port.

| # | Case | Expectation |
|---|---|---|
| C1 | Valid token, `POST /jobs` | `201`; a draft reaches the queue with referrer and user agent. |
| C2 | No token / wrong token | `401`; after 10, `429`. |
| C3 | `Origin: https://evil.example` with a valid token | `403`. |
| C4 | `Host: evil.example:47611` | `403`. |
| C5 | Connect to the LAN address | Connection refused. |
| C6 | Body of 300 KiB; 100 headers; chunked body; slow-loris (1 byte per second) | `413` / closed / closed / closed within 5 s. |
| C7 | `url` of `file:///etc/passwd`, `javascript:`, `data:` | `400`. |
| C8 | Preflight from `chrome-extension://abc` | Allowed, origin echoed. From `https://x` | no CORS headers. |
| C9 | Fuzz: 10,000 random byte sequences | No crash, no hang, memory stable. |
| C10 | Token regenerate | Old token `401` immediately. |
| C11 | Cookies posted | Stored only in the secret store; absent from `jobs.json` and logs. |
| C12 | Chromium end to end (manual or scripted with a local test page served by `rangeserver`) | Clicking a `.zip` link over the minimum size lands in MacDM and the browser download disappears; with MacDM quit, the browser downloads normally. |
| C13 | Bypass key held | Browser downloads normally. |
| C14 | Safari end to end | Context menu and click interception both add the job. |
| C15 | `macdm://add?url=…` from a web page | Add sheet appears; nothing is added without confirmation. |
| C16 | Shortcuts "Add Download" | Job added; result returned. |
| C17 | Hand-offs of 1 file and of 12 links, then the popup is opened | Badge "1", then "13" on green, then empty; a new service worker shows the same count; a private window adds nothing. |
| C18 | Six files sent, the browser restarted | The popup lists the latest five, by name; a click on a row opens `macdm://show?id=…` for a download MacDM named, else `macdm://show`; storage holds no address. |
| C19 | A hand-off on a page with the content script, without it, and on a page the extension may not touch | A note by message; a note by `executeScript`; no note and no error. None with `showPageNote` off. |
