# 15 — Import from Other Download Managers and Torrent Apps

Modules: `MacDMImport` (`OtherApp`, `OtherAppImporter`, a reader for each app, `OtherAppResolver`, `TorrentCloner`), `MacDMTorrent` (`TorrentImport.swift`, `Bencode`) and the app (`ManagerImportSession`, `OtherAppImportSession`, `ManagerImportSheet`). HyperDM is one of the apps in the sheet and keeps its own importer and rules: spec/03.

## 1. What is read, and what is never read or written

| App | Kind | Read, below the home folder |
|---|---|---|
| Transmission | Torrent app | `Library/Application Support/Transmission/Torrents` and `Resume` |
| qBittorrent | Torrent app | `Library/Application Support/qBittorrent/BT_backup`; whether `torrents.db` exists |
| Deluge | Torrent app | `.config/deluge/state/torrents.fastresume` (or `.bak`) and `state/*.torrent` |
| aria2 | Download manager | `.aria2/aria2.conf`, else `.config/aria2/aria2.conf`: only `save-session`, `input-file` and `dir`; the session file that it names; torrent files that the session names |
| Motrix | Download manager | `Library/Application Support/Motrix/download.session`; torrent files that it names |

Of downloads: size, date and content of the files that these lists name, nothing else.

Never read: Deluge's `torrents.state` (a Python pickle, which is a program and not data), aria2's `.aria2` control files (only whether one exists), passwords, cookies and headers in aria2's settings and session.

Never written, moved, renamed or deleted: anything of the other apps, their downloads included. Everything is opened with `O_RDONLY` through `ReadOnlyFile`. No app is started, quit, asked or scripted. Nothing leaves the Mac, and links appear in no log.

`MACDM_IMPORT_HOME` stands for the home folder. A run with its own data directory and without this variable looks in `import-home` inside that directory, never at the owner's.

## 2. The flow

File > "Import from Download Manager…" and Settings > Import open one sheet for HyperDM and all apps here; the welcome window has the same sections in its import step (spec/14).

1. **Look.** An app is listed when its folder holds a list. The scan counts for each app: finished and unfinished downloads, complete and unfinished torrents, and what is left out and why. It writes nothing. With no app found, the sheet says so and names those it looks for.
2. **Choose.** One checkbox for each app. HyperDM's section keeps its list, settings and options.
3. **Import.** HyperDM first, then the others together, all or nothing: Stop, an error, or quitting MacDM removes every copy and record that was made, and no job has been added. What was imported from HyperDM before that stays. Quitting waits for that removal, also when the sheet has gone already (the same for the browser import).
4. **Result.** Counts, whose data was taken over, what starts from the beginning and why, what was left out and why.

Importing again adds nothing twice: a torrent is known by any of its hashes, a link by path or by link and size. When two apps have the same torrent, a complete one goes before one that is not. At most 20,000 are added in one import; the next one adds the rest.

Left out, with a count: already in MacDM; repeated; links that are not `http`, `https` or `magnet`; torrents whose `.torrent` file is missing or damaged; damaged entries. One damaged entry does not stop the others.

### 2.1 Torrents

| In the other app | In MacDM |
|---|---|
| It says that all wanted files are complete, and each is there with its full size, in one file or folder of its own | Completed, at that place, not seeding. "Start Seeding" and "Check Files" check every piece, for reading only |
| Some data is there | Paused. The files are cloned (APFS, no space taken) into MacDM's own `<name>.macdmpart` next to them, with a record that nothing is verified: every piece is checked at the first start, right ones are kept |
| No data, or the disk cannot clone | Paused, from the beginning; the reason is reported. MacDM makes no full copies of torrents |
| A magnet link without file list | Paused, as a magnet link |

- Nothing starts by itself, so two apps never write the same files. The sheet tells the owner to stop the torrent in the other app before starting it in MacDM, or to remove it there but keep its files.
- Taken over: which files are wanted, priorities, new names, trackers, web seeds, uploaded bytes, dates.
- Files without a folder of their own (qBittorrent's "Don't create subfolder") count as "some data is there": MacDM would otherwise treat the folder around them as the torrent.
- A damaged torrent whose files are still the other app's is not repaired by itself, because a repair renames its files. A warning says so, and "Download Again" repairs it. Once MacDM has put the files together itself (from its own copy, from the beginning, or by "Download Again"), they are its own (`JobOrigin.otherApp(ownsFiles: true)`) and damage is repaired as with any torrent.
- When a torrent from another app turns out to be complete in place, it is not sorted into a category folder, renamed or extracted (spec/13 section 4 otherwise).
- Commands that the owner gives for a job in MacDM (move, rename, remove with data) do what they say, also with these files.

### 2.2 Links

- **Complete**: an ordinary file that is not empty is at `dir`/`out` (without `out`: the name in the link), with no `.aria2` file beside it, the entry is not paused, and the file was last changed at least 10 minutes ago. It becomes a completed job at that place.
- The 10 minutes: aria2 can make a file in its whole size before it writes the `.aria2` file, which it does at most every `auto-save-interval` (0 to 600 seconds, by its manual). A younger file with no `.aria2` file may still be in the making, so it counts as unfinished. The same holds for the files of a torrent of aria2 or Motrix. An aria2 that is set never to write that file while it runs (`auto-save-interval=0`) and that stands still for 10 minutes is not told apart.
- **Anything else** is paused, from the beginning, under MacDM's own part file. aria2's partial files are neither used nor touched, and a finished download gets a number when the name is taken.
- Taken over: all links of an entry (the others become mirrors), folder, name, referring page, browser identification, SHA-256. Not taken over: user names and passwords, cookies, other headers. Such a download may need a new link or sign-in.
- aria2 makes no control file for some downloads that it cannot resume. Such a file can look complete here; the file itself is not changed.

### 2.3 Untrusted input

Limits: 10 MiB for a `.torrent`, 32 MiB for one torrent's progress, 64 MiB for a session, 256 MiB for Deluge's file; the bencode decoder limits depth and number of values. A path must be absolute and without `..`; names from a list must stay below their folder; a save path that is a file, or that is inside MacDM's or an app's own data, is replaced by the download folder.

## 3. Formats

Each is taken from the project's own source or manual, read on 2026-12-28. Where a source could not confirm something, it is not used.

### 3.1 Transmission

Sources: `transmission/transmission`, `libtransmission/platform.cc`, `session.cc`, `torrent-metainfo.cc`, `resume.cc`, `torrent-files.h`, `block-info.h`, `quark.cc`, `macosx/Controller.mm`; key names compared for 3.00, 4.0.6, 4.1.0 and `main`.

- `Torrents/<hash>.torrent` or `.magnet` (text), with `Resume/<hash>.resume`; older ones are `<name>.<16 digits>`, with the same stem in both folders. Up to version 3 a magnet link is a `.torrent` with a `magnet-info` dictionary (`info_hash`, `display-name`).
- The resume file is a bencoded dictionary: `destination`, `incomplete-dir`, `files` (paths with the folder of the torrent), `dnd` and `priority` for each file, `added-date`, `done-date`, `uploaded`, `progress`. Version 4.1 writes `_` for `-`.
- `progress.blocks` is `all`, `none`, or one bit for each block of 16 KiB, the highest bit first. Unfinished files end in `.part`.

### 3.2 libtorrent resume data

Source: `arvidn/libtorrent`, `src/write_resume_data.cpp`, `src/read_resume_data.cpp` (RC_2_0). A bencoded dictionary: `save_path`, `name`, `info-hash`, `info-hash2`, `pieces` (one byte for each piece, lowest bit: there), `seed_mode`, `mapped_files`, `file_priority` (0 not wanted, 4 normal, 7 highest), `trackers`, `url-list`, `added_time`, `completed_time`, `total_uploaded`. The lists by file count padding files too.

### 3.3 qBittorrent

Sources: `qbittorrent/qBittorrent`, `src/base/profile_p.cpp`, `src/base/bittorrent/sessionimpl.cpp`, `bencoderesumedatastorage.cpp`, `torrentimpl.cpp`, `common.h`.

- `BT_backup/<id>.fastresume` is libtorrent's dictionary with `qBt-savePath` (the final folder) and `qBt-downloadPath`. `<id>.torrent` holds the `info` dictionary without trackers; without it the file list is not known yet and the hash and trackers make a magnet link.
- Unfinished files end in `.!qB`.
- With "SQLite database" as resume data storage the list is in `torrents.db`. It is not read; the sheet says how to change that in qBittorrent. While it is there `BT_backup` is not read either: qBittorrent leaves the old files behind when it changes to the database, and deletes the database when it changes back.

### 3.4 Deluge

Sources: `deluge-torrent/deluge`, `deluge/common.py` (`get_default_config_dir`), `deluge/core/torrentmanager.py`, `deluge/core/torrent.py`. `state/torrents.fastresume` is a bencoded dictionary from torrent id to a string that holds libtorrent's dictionary, itself bencoded.

### 3.5 aria2 and Motrix

Sources: `aria2/aria2`, `doc/manual-src/en/aria2c.rst` (Files, `--save-session`, `--input-file`, `--out`, `--select-file`, `--index-out`, Control File), `src/SessionSerializer.cc`, `src/UriListParser.cc`, `src/OptionHandlerImpl.cc`, `src/HttpResponse.cc`; `agalwood/Motrix`, `src/main/utils/index.js`, `src/main/core/Engine.js`; Electron, `docs/api/app.md` (`userData`).

- An entry is a line of links with tabs between them, a magnet link, or the path of a `.torrent` file, followed by ` name=value` lines. `#` begins a comment.
- aria2 has no default place for its session. Without `save-session` or `input-file` in `aria2.conf` there is nothing to import, and the sheet says so. A list given on the command line only, or a settings folder moved with `XDG_CONFIG_HOME`, is not found.
- A compressed session (`.gz`) is not read.

### 3.6 Left out

- Folx, Free Download Manager, JDownloader: no public description of their files.
- Persepolis, WebTorrent Desktop: their formats have not been confirmed.

## 4. After a crash

An import writes down what it makes, as it makes it, in a journal of its own in `import-journal/` in MacDM's data folder: the torrents it saved for MacDM's client, and each copy of an unfinished torrent with the device and file number of what is at its place. The folder of a copy is written down before anything is cloned into it.

- An import that is stopped or fails takes back what it made and removes its journal. One that ends removes it when the list of downloads is on the disk with the new jobs.
- A crash or a power cut leaves the journal. At the next launch, when the list is loaded, MacDM takes back what the journals name for downloads that the list does not have, and removes them. What the list has is kept.
- A copy is deleted only when its name is that of a partial download of MacDM's own and the device and file number are still those that were written down. A journal can therefore not make MacDM delete anything else, and nothing of another app's is touched.
- Not covered: a crash in the instant between making a copy and writing it down leaves that one copy, which takes no space of its own.

## 5. Tests

`OtherAppTests` (package) makes home folders with generated torrents and runs the real torrent client on what was imported; `OtherAppImportTests`, `WelcomeTests` and `LiveAppTests.torrentsOfAnotherAppStayWhereTheyAre` cover the app. Every test compares the other app's files before and after, or uses only made-up folders in a temporary directory.
