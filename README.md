# MacDM

A native internet download manager for the modern Mac.

MacDM splits each download across many connections, resumes what was interrupted, catches downloads from your browser, and handles torrents in the same window. It is written in Swift and SwiftUI, looks and behaves like a Mac app, and has no account, no telemetry and no paid tier.

![MacDM's main window](docs/images/main-window.png)

## What it does

**Fast, resumable downloads**

- Up to 32 connections per file, or up to 256 if you allow it, added only while they make the download faster and dropped when they stop paying or a server pushes back.
- Slow segments are split again so the fast connections take over their work.
- Mirrors: several links to the same file are used together.
- Pause, quit or lose the network; the download carries on from where it stopped.

**Browser capture**

- An extension for Safari, Chrome, Chromium, Brave, Edge, Arc and Vivaldi hands downloads to MacDM. You choose which file types and sizes it takes.
- Links you copy can be offered too, and anything can be dragged to the window or the Dock icon.

**BitTorrent**

- Torrent files and magnet links, version 1, version 2 and hybrid.
- DHT, peer exchange, local peer discovery, uTP, protocol encryption, web seeds and automatic port forwarding.
- File selection and priorities, sequential download, per-torrent limits, seeding goals, a watch folder, a blocklist and a proxy.
- Create torrents from a file or folder.
- Search asks only the Torznab addresses you add. None are built in.

**Staying organised**

- A queue with priorities, speed limits, and hours in which downloads may run.
- Categories that sort files into folders by type.
- A list or a tree of the folders your downloads are saved in.
- A menu bar item with the current speed and time left.
- RSS and Atom feeds that add new items matching your filters.

**After a download**

- SHA-256 verification.
- Archives are extracted, including RAR, with the 7-Zip that MacDM carries.
- Open or reveal the file, run a command, or call a webhook.

## Requirements

- macOS 26 or later. Built and tested on Apple silicon.
- To build: Xcode 26 and [XcodeGen](https://github.com/yonaskolb/XcodeGen).

## Install

### Download

Get the DMG from the [latest release](https://github.com/Mugambi-Ian/MacDM/releases/latest), open it, and drag MacDM into Applications. It runs on Apple silicon Macs with macOS 26.

The release is not notarized by Apple, so macOS stops the first launch. Open MacDM once, then go to System Settings > Privacy & Security and choose Open Anyway. This is needed only the first time.

### Build from source

```bash
brew install xcodegen
```

```bash
scripts/build.sh --release --install
```

The script signs with an Apple Development identity when the Mac has one, and ad-hoc otherwise. Either works on the Mac that built it. The first build downloads the 7-Zip source (pinned by version and checksum) to build the archive tool.

On first launch a welcome window offers to pick a download folder, import the download history of your browsers, and set up the browser extension. Each step can be skipped, and Help > Welcome to MacDM shows it again.

## Privacy

- MacDM sends nothing about you or your downloads anywhere. There is no analytics.
- The check for new versions is off until you turn it on in Settings, or choose MacDM > Check for Updates. It asks GitHub for the newest release number and sends nothing else. GitHub sees your IP address, as any website does. Nothing is downloaded or installed for you.
- Importing from a browser reads only its profile names, download lists and list of extensions. It never writes to a browser's files.
- The browser extension talks only to the MacDM app on the same Mac.

## Command line

`macdm-cli` uses the same engine without the app:

```bash
swift run --package-path Packages/MacDMCore macdm-cli get https://example.com/file.iso --out ~/Downloads
```

It can also resume a download from its sidecar file and create torrents. Run it with `--help` for the rest.

## Development

```bash
scripts/run.sh
```

builds a debug copy and opens it with its own data folder, so it never touches your real downloads.

```bash
scripts/test.sh
```

runs everything. `scripts/test.sh Engine` runs one module, and `MACDM_SKIP_UI_TESTS=1` leaves out the UI tests, which take over the screen. The tests use only local servers and temporary folders.

| Path | What is there |
|---|---|
| `App/MacDM` | The SwiftUI app and its tests |
| `Packages/MacDMCore` | The engine, queue, torrent client, post-processing, feeds and the command-line tool. No third-party Swift dependencies. |
| `Extensions` | The browser extension and its Safari container |
| `Tools` | Local test servers and reference implementations used by the tests |
| `SPEC.md`, `spec/` | The specification the app was built from |

## Not included

- Firefox is not supported by the browser extension.
- Streaming video (HLS and DASH) is in the code but switched off in this version.
- DRM-protected content is not supported, and will not be.

## Third-party software

MacDM carries [7-Zip](https://www.7-zip.org) by Igor Pavlov, built from source with its RAR decoders. 7-Zip is under the GNU LGPL; the RAR decoders are under the unRAR licence, which allows unpacking only. Both licence texts are bundled inside the app.

## Licence

MacDM is released under the [MIT licence](LICENSE). The bundled 7-Zip keeps its own licences, named above.
