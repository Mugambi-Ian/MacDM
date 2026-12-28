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

File types, minimum size, and site lists come from `GET /settings/capture`, cached for 60 s.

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

A brief badge ("✓" for 2 s) on the toolbar icon confirms a hand-off.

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
- The toolbar badge shows the count. The popup lists each item with host, type, and a "Download" button, which posts with `kind` `hls` or `dash`, the page URL as referrer, and the request's user agent.
- Until M3 ships, playlist items are hidden and only direct `video/*` files are listed.

### 4.7 Popup

Width 320: connection state ("Connected" / "MacDM is not running" / "Not paired — open Options"); master switch; "Disable on this site" toggle; detected media list; up to 5 active downloads from `GET /jobs?state=active` with progress; "Open MacDM" (opens `macdm://show`).

### 4.8 Options page

Token field with Paste and Test buttons; port; the toggles from 4.2; the bypass key picker; the disabled-sites list. A short explanation of what is sent to MacDM and that nothing leaves the Mac.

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
