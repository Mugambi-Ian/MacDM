# 14 — Onboarding, Import from Browsers, Extension Set-up

Modules: `MacDMImport` (`BrowserImporter`, `BrowserFinder`, `HistoryDatabase`, `ExtensionDetector`) and the app (`WelcomeModel`, `BrowserImportSession`, `ExtensionSetupModel`).

## 1. What is read, and what is never read or written

| Read | For |
|---|---|
| `Local State` of each browser, `profile.info_cache` names only | Profile names |
| `History` of each profile, tables `downloads` and `downloads_url_chains` only | Import |
| `Preferences` and `Secure Preferences` of each profile, `extensions.settings` entries only | Whether MacDM's extension is loaded |
| Size and date of files that a download list names; the content of a `.crdownload` that is continued | Import |

Never read: visited pages, searches, bookmarks, cookies, passwords, or sign-in data. `History` holds the visited pages too, in tables that no statement of MacDM's names. The page a download came from is part of the download list and is used as its referrer.

Never written: anything inside a browser's folder, and the browser's own partial and finished files. `History` is opened for reading only, copied with its journal or log to a private folder (mode 0700) in the temporary folder, and SQLite opens only the copy, read-only. The copy is deleted when the profile has been read; copies left by a crash are deleted after an hour, at the next look. Nothing leaves the Mac, and links appear in no log.

## 2. Import from browsers

Browsers: Google Chrome, Chromium, Brave, Microsoft Edge, Arc, Vivaldi. The scan counts, the import adds. Nothing is added before the owner clicks Import.

| Entry | Becomes |
|---|---|
| Complete, and an ordinary file is at its path | Completed, pointing at the file where it is |
| Complete, file gone | Left out by default; can be listed as history |
| Interrupted, or in progress while the browser is closed | Paused |
| Cancelled | Left out by default; when chosen, paused, from the beginning |

Always left out, with a count and a reason: files the browser warned about and the owner did not keep (an unknown danger number counts as dangerous); links that are not `http` or `https`; unfinished and cancelled entries that a form fetched (`http_method` is not GET), since their link alone brings something else; what MacDM has already (the same path, or the same link and size); repeats within the list; entries still downloading while the browser is open; incomplete entries, and finished ones with a folder or a link where the file was; and what is beyond the limits (200,000 entries read for each profile, 20,000 added in one import, the newest first).

User names and passwords in links are dropped. The referrer is cut to the site for another site, and left out from `https` to `http`. For unfinished entries a folder inside a browser's data or MacDM's own is replaced by the download folder; finished entries there are left out, since the list can move a finished file to the Trash.

**Partial files.** Continued only when all of this holds: a regular file ending in `.crdownload`, whose length is exactly the bytes the browser recorded; the full size is known; more than 1 MiB is there; it has not changed for some seconds; and there is a strong `ETag` or a `Last-Modified`. The file is cloned or copied, the last part is dropped as in spec/03, and the engine's validators reject a file that has changed on the server. Otherwise the download starts from the beginning, and the result says why. A browser that fetches one file over several connections leaves gaps; its file is longer than the bytes recorded, so it is not continued.

**Problems** belong to one profile and do not stop the others: no history, busy (a change half written, which only the browser may undo), damaged, unknown format, too large, too slow, unreadable. A lock that the browser holds does not matter.

Stopping an import, or quitting MacDM, adds nothing and removes the copies already made.

## 3. Welcome window

Opens by itself once, over the main window, when the list has loaded; `Settings.welcomeShown` is set as soon as it is on screen. Reopened from Help and Settings > Import. Steps:

1. **Welcome**: two lines, and the download folder with "Choose…".
2. **Import**: other download managers and torrent apps that were found (spec/15), HyperDM (only when its data is there; spec/03) and the browser profiles. Nothing is read before this step. One Import button; HyperDM goes first, then the other apps, then the browsers. A folder chosen in step 1 is kept when settings are imported.
3. **Browser extension**: section 4.
4. **Done**: what was set up and what was not, and where each is found later.

"Not Now" closes the window from step 1 and passes over the import. Closing the window stops an import from browsers or other apps. One from HyperDM finishes, and its result is there when the window is opened again. Imported downloads never start by themselves. Only one import can be open at a time.

File > "Import from Browser…" opens section 2 as a sheet.

## 4. Extension set-up

In the welcome window, and in its own window from Settings > Capture and Help. The owner chooses a browser profile or Safari. Shown and kept up to date every two seconds: whether the extension is loaded (a hint: browsers save that list late; anything unreadable is "Not detected") and whether the browser has connected since MacDM opened. The extension reports only a browser's name, not its profile, and Chromium, Arc and Vivaldi report as Chrome.

Chrome and its relatives: "Open Page" opens the browser with that profile at its extensions page and copies the address, since a browser may refuse such a page from outside; turn on Developer mode; "Show Folder" reveals the extension folder and copies its path; "Copy Token". Safari: allow unsigned extensions, turn on MacDM ("Open Settings" calls `SFSafariApplication.showPreferencesForExtension`), "Copy Token".

MacDM installs nothing in a browser, uses no management policy, and scripts no browser. With `MACDM_DISABLE_SYSTEM_HOOKS=1` no app is opened, the Finder shows nothing, and the pasteboard is left alone.
