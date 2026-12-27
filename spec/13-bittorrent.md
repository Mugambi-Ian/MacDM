# 13 — BitTorrent and Magnet Links

Module: `MacDMTorrent`. Milestone: M3. Builders: Opus for the protocol core and DHT, Sonnet for UI and capture integration.

Added 2026-12-27 at the owner's request. It reverses the earlier non-goal "BitTorrent, magnet links". MacDM downloads `.torrent` files and magnet links with its own client written in Swift on Network.framework. No external torrent program and no third-party library is used, in keeping with SPEC.md section 2.

---

## 1. Scope

### Supported

| Area | Standard | Notes |
|---|---|---|
| Metainfo, peer wire protocol | BEP 3 (version 1 torrents) | Single-file and multi-file |
| Tracker list | BEP 12 | Tiers, shuffled within a tier |
| HTTP and HTTPS trackers | BEP 3, BEP 23 compact peers, BEP 7 IPv6 peers | Through `URLSession` |
| UDP trackers | BEP 15 | Through `NWConnection` |
| Extension protocol | BEP 10 | |
| Magnet links, metadata from peers | BEP 9 | `urn:btih:` with 40 hex or 32 base32 characters |
| DHT | BEP 5 | IPv4; can be turned off |
| Peer exchange | BEP 11 | |
| Private torrents | BEP 27 | DHT and peer exchange disabled for them |
| Web seeds | BEP 19 | Fetched with ranged HTTP requests; optional for the first build, see section 12 |
| Incoming connections | | Listener on a configurable TCP port; works when the port is reachable |
| Seeding | | While downloading, and after completion per section 9 |

### Not supported in version 1 (stated in the UI where it matters)

- uTP (BEP 29): TCP only.
- Protocol encryption (MSE/PE): peers that require it cannot be used.
- NAT traversal (UPnP, NAT-PMP, PCP): the owner forwards the port manually if they want incoming connections.
- Version 2 torrents (BEP 52). Hybrid torrents are used as version 1. Pure version 2 torrents and `urn:btmh:` magnets are refused with a clear message.
- Local peer discovery, super-seeding, torrent creation, tracker scrape, torrent search of any kind.

Consequence to state in Settings > Torrents: "MacDM connects over TCP without encryption, so it reaches fewer peers than some torrent apps."

---

## 2. Inputs

| Input | Handling |
|---|---|
| `.torrent` file opened, dropped on the window or Dock icon, or chosen in the Add sheet | Parsed; Add sheet switches to the torrent variant (section 10.1). Info.plist declares the document type (`org.bittorrent.torrent`, extension `torrent`, role Viewer). |
| Magnet link pasted, dropped, from the clipboard watcher, the browser extension, Services, Shortcuts | Same. Info.plist registers the `magnet` URL scheme. Opening a magnet link in any browser offers MacDM. |
| `http(s)` URL that returns a torrent file (`application/x-bittorrent` or `.torrent` path) | Downloaded as a normal small job into `torrents/` in the data directory (not the Downloads folder), then opened as a torrent. Size limit 10 MiB. |
| RSS enclosure of type `application/x-bittorrent` or a `magnet:` link | Creates a torrent job (replaces the "skipped" rule in spec/10 section 3). |
| `macdm://add?url=magnet:…` | Add sheet, as for other URLs. |

A magnet link or torrent added through any path that does not show the Add sheet (clipboard auto-add, extension without confirm, feed auto-download) downloads all files to the default folder.

Duplicate rule: a torrent whose info-hash already exists in the list is not added again; its trackers are merged into the existing job (unless private) and the existing job is selected.

---

## 3. Model

`JobKind` gains `.torrent`. `Job` gains `torrent: TorrentState?` (nil for other kinds).

```swift
public struct TorrentState: Codable, Sendable, Equatable {
    public var infoHash: String                 // 40 lowercase hex
    public var magnet: String?                  // original magnet URI, if added that way
    public var metadataComplete: Bool           // false while fetching metadata for a magnet
    public var pieceLength: Int64
    public var pieceCount: Int
    public var isPrivate: Bool
    public var files: [TorrentFile]             // path components, length, wanted, priority
    public var trackers: [[String]]             // tiers
    public var webSeeds: [String]
    public var uploadedBytes: Int64
    public var downloadedBytes: Int64           // verified payload
    public var seeding: SeedingState            // .notStarted, .active(since:), .stopped(reason)
    public var seedPolicy: SeedPolicy?          // nil: settings default
}

public struct TorrentFile: Codable, Sendable, Equatable {
    public var path: [String]                   // sanitised components, relative
    public var length: Int64
    public var wanted: Bool
    public var priority: Int                    // -1 low, 0 normal, 1 high
}

public enum SeedPolicy: Codable, Sendable, Equatable {
    case stopWhenComplete
    case untilRatio(Double)                     // default 1.0
    case untilMinutes(Int)
    case forever
}
```

For a torrent job: `Job.name` is the torrent name; `sources[0].url` is the magnet URI or a `file:` URL of the stored metainfo; `totalBytes` is the sum of wanted files; `receivedBytes` is verified wanted bytes; `connectionPolicy` is ignored; `expectedSHA256` is unused.

Status: no new `JobStatus`. A torrent job becomes `completed` when all wanted pieces are verified and the files are in place. Seeding afterwards is runtime activity on a completed job, reported through `QueueEvent.activity` ("Seeding") and does not occupy a download slot. Launch restarts seeding for completed torrents whose policy has not been met.

Settings additions:

| Setting | Default | Meaning |
|---|---|---|
| `torrentPort` | 51413 | TCP listener and UDP (DHT) port |
| `torrentListenEnabled` | true | Accept incoming peer connections |
| `torrentMaxPeersPerTorrent` | 50 | |
| `torrentMaxPeersTotal` | 200 | |
| `torrentDHTEnabled` | true | |
| `torrentPEXEnabled` | true | |
| `torrentUploadLimit` | 0 | bytes/s, 0 = none |
| `torrentUploadSlots` | 4 | Unchoked peers per torrent |
| `torrentSeedPolicy` | `.untilRatio(1.0)` | |

The global and per-job download limits and the schedule and bandwidth windows of spec/04 apply to torrent downloads. When a schedule window closes, both downloading and seeding stop.

---

## 4. Files on disk

| Path | Contents |
|---|---|
| `<data>/torrents/<infohash>.torrent` | The metainfo (as received for files; reconstructed `info` plus trackers for magnets) |
| `<data>/torrents/<infohash>.resume` | Bitfield of verified pieces, per-file state, uploaded and downloaded counters, known peers (up to 200); written atomically every 5 s while active |
| `<data>/dht.dat` | DHT node id and up to 300 good nodes; written every 10 minutes and on quit |

Payload layout in the destination directory:

- Single-file torrent: `<name>.macdmpart` while incomplete, renamed to `<name>` on completion.
- Multi-file torrent: directory `<name>.macdmpart/` containing the files at their relative paths, renamed to `<name>/` on completion.
- Files are created sparse at full length when first written.
- Pieces that straddle a wanted and an unwanted file store the unwanted part in `<name>.macdmpart/.macdm-pad/<file index>` so unwanted files are not created. The pad directory is deleted on completion.
- On completion each file gets the quarantine attribute and where-froms (`magnet:?xt=urn:btih:<hash>` only, no tracker URLs), then the job passes through post-processing (spec/09) from the sort stage onward; the checksum stage is skipped.

Path safety, applied when the metainfo is parsed and again before any file is opened:

1. Each path component is sanitised with `FileName.sanitise`. Components equal to `.` or `..`, empty components, and absolute paths reject the whole torrent (`.unsafePath`).
2. Total path length over 1,024 bytes, more than 100,000 files, or two files mapping to the same sanitised path (case-insensitively) reject the torrent.
3. Files are opened with `openat` relative to the torrent's root directory with `O_NOFOLLOW`; an existing symbolic link in the way is an error, never followed.
4. `info.name` is sanitised the same way; it never contains a separator.

---

## 5. Metainfo and bencode

Bencode decoder: iterative or depth-limited to 100, input limit 10 MiB (metainfo) or 64 KiB (messages), integers must fit `Int64` with no leading zeros or `-0`, dictionary keys must be byte strings in sorted order (unsorted keys are accepted for reading but the raw `info` byte range is always taken from the input, never re-encoded, so the info-hash is exact), no trailing data.

Metainfo requirements: `info.name`, `info.piece length` (power of two between 16 KiB and 64 MiB), `info.pieces` (length a multiple of 20 and matching the piece count implied by total length), exactly one of `info.length` or `info.files`. Total size up to 1 TiB. Files with a `path.utf-8` variant prefer it. Padding files (BEP 47 `attr` containing `p`) are never written to disk.

Info-hash: SHA-1 of the raw `info` value bytes (`CryptoKit.Insecure.SHA1`).

---

## 6. Peer protocol

1. Handshake: `pstrlen 19`, `BitTorrent protocol`, reserved bytes with the extension bit (BEP 10) and the DHT bit set, info-hash, peer id. Peer id: `-MD0100-` followed by 12 random bytes, generated per session.
2. Messages handled: choke, unchoke, interested, not interested, have, bitfield, request, piece, cancel, port, extended. Unknown ids are ignored. A message longer than 16 KiB + 13 bytes for `piece`, or 1 MiB for `bitfield` and `extended`, or 64 bytes for the rest, disconnects the peer.
3. Block size 16 KiB. Requests for other lengths from peers are served up to 128 KiB, larger ones disconnect.
4. Request pipeline per peer: start at 5 outstanding requests, raise toward `rate / 16 KiB` per second, cap 250.
5. Timeouts: handshake 10 s; no message for 2 minutes sends keep-alive; no message for 4 minutes disconnects; a requested block not received in 60 s is released to other peers and the peer is marked snubbed.
6. Piece selection: the first 4 pieces at random among those available; then rarest first with ties broken at random; pieces of higher-priority files first; a partly downloaded piece is finished before a new one starts. End game when every missing block is requested: request remaining blocks from all unchoked peers and cancel on receipt.
7. Verification: each completed piece is hashed (SHA-1) off the network queue. A failed piece is discarded and re-downloaded; the peers that supplied blocks to it get a strike; 3 strikes bans the address for the session.
8. Uploading and choking: `torrentUploadSlots` peers unchoked, re-evaluated every 10 s by download rate from them (by upload rate to them when seeding); one optimistic unchoke rotated every 30 s. Requests are served from verified pieces only. Upload is charged to a token bucket (`torrentUploadLimit`); download is charged to the same global and per-job buckets as HTTP jobs.
9. Connection management: at most `torrentMaxPeersPerTorrent` per torrent and `torrentMaxPeersTotal` overall; half-open connection attempts limited to 20; failed addresses back off 1, 5, 30 minutes; one connection per address per torrent; connections to self are detected by peer id and dropped.
10. Incoming connections: accepted only for info-hashes of active torrents; at most 10 new connections per second overall; the handshake must arrive within 10 s.

All peer input is untrusted. Every length, index, and offset is range-checked before use; arithmetic is checked.

---

## 7. Trackers

1. Announce to the first working tracker of each tier in order (BEP 12), with `started`, periodic, `completed`, and `stopped` events, `compact=1`, `numwant=80`, port, uploaded, downloaded, left, and a random `key`.
2. Honour `interval` (minimum 60 s) and `min interval`; on failure back off 1, 2, 5, 15, 30 minutes.
3. HTTP(S): `URLSession` with a 30 s timeout, response limit 1 MiB, redirects followed within http(s) only.
4. UDP (BEP 15): connect then announce, retransmit with the specified back-off up to 4 tries, connection id reused for 60 s, transaction ids random and verified.
5. `stopped` is sent on pause, removal, and quit, with a 3 s limit so quitting is not held up.
6. Tracker status (working, last error, next announce, peers returned) is kept for the details popover. Tracker URLs can contain private passkeys: they are never logged, never included in notifications, webhooks, diagnostics, or where-froms.

---

## 8. DHT and magnet links

### 8.1 DHT (BEP 5)

1. One DHT node for the app, on UDP `torrentPort`, started when at least one non-private torrent is active and `torrentDHTEnabled` is on; stopped 10 minutes after the last one ends.
2. Node id: 20 random bytes, persisted in `dht.dat`.
3. Routing table: 160 buckets of 8, standard good/questionable/bad node states, bucket refresh every 15 minutes.
4. Bootstrap: nodes from `dht.dat`; nodes learned from peers' `port` messages; and, only if those give fewer than 8 good nodes, the well-known routers `router.bittorrent.com:6881`, `dht.transmissionbt.com:6881`, `router.utorrent.com:6881`.
5. Queries sent: `ping`, `find_node`, `get_peers`, `announce_peer`. Queries answered: the same four, with write tokens that rotate every 5 minutes; stored peers per info-hash capped at 100 and expiring after 30 minutes; total stored info-hashes capped at 1,000.
6. Lookups: iterative, alpha 3, k 8, at most 100 nodes contacted per lookup; re-announced every 15 minutes per active torrent.
7. Limits: incoming packets over 1,500 bytes dropped; at most 200 incoming queries handled per second, the rest dropped; malformed packets ignored; responses must match an outstanding transaction id and source address.

Privacy note (shown in Settings > Torrents next to the DHT switch): "DHT finds peers without a tracker by contacting other BitTorrent users, including three public bootstrap servers the first time." This is the one place MacDM contacts hosts the owner did not name; SPEC.md section 2 goal 4 is amended accordingly.

### 8.2 Magnet links

1. Parse `xt=urn:btih:<40 hex | 32 base32>` (required), `dn` (display name until metadata arrives), every `tr` (trackers, one tier each), `ws` (web seeds), `x.pe` (peer addresses). Other parameters are ignored. `urn:btmh:` only: refused as version 2.
2. The job is created at once with `metadataComplete = false`, shown as "Getting torrent information…".
3. Peers come from the magnet's trackers, DHT, and `x.pe`.
4. Metadata exchange (BEP 9): request `ut_metadata` pieces of 16 KiB from peers that advertise it, from up to 4 peers at once; `metadata_size` must be between 1 byte and 10 MiB and consistent across the peers used; the assembled bytes must hash to the info-hash, else they are discarded and the supplying peers get a strike.
5. With valid metadata: store the metainfo, apply section 4's path checks, set sizes and files. If the job came through the Add sheet with "Choose files after information arrives" ticked, pause and present the file list; otherwise start downloading every file.
6. No metadata within 10 minutes with zero peers found: the job fails with `noPeers` ("No one sharing this torrent could be reached"); it retries when the owner resumes.

### 8.3 Peer exchange (BEP 11)

`ut_pex` sent at most once a minute per peer with up to 50 added and 50 dropped addresses; received lists limited to 200 addresses per message and one message per 30 s per peer. Never used for private torrents.

---

## 9. Seeding

1. While downloading, MacDM uploads to peers under the choking rules. The protocol depends on this; it cannot be turned off, only limited with `torrentUploadLimit`.
2. After completion the torrent seeds according to its seed policy, default "until ratio 1.0". The ratio is uploaded bytes divided by the torrent's wanted size.
3. Seeding stops when the policy is met, when the owner chooses "Stop Seeding", when the job is removed, when a schedule window closes, or when MacDM quits. It resumes at next launch if the policy is still unmet.
4. Seeding never prevents the Mac from sleeping and does not count as "active" for the after-all actions of spec/09 section 7, the Dock badge, or the quit confirmation; the quit alert mentions it only as "1 torrent is seeding."
5. If the files are moved or deleted while seeding, the first read error stops seeding for that torrent with a warning.

---

## 10. User interface

### 10.1 Add sheet, torrent variant

Replaces the Connections control with:

- Torrent name, total size, number of files, and for magnets "Information will be fetched from peers".
- A file outline (name, size, checkbox) with "Select All" and "Select None"; hidden behind a disclosure for single-file torrents. Total of the selection shown and checked against free space.
- "Choose files after information arrives" (magnets only, default off).
- Save to; Category; Start immediately.
- Advanced: trackers (editable list, hidden for private torrents), seeding (Default / Stop when complete / Until ratio … / Until … minutes / Forever), speed limits.

### 10.2 Main window

- Sidebar Library gains "Seeding" (`arrow.up.circle`), listing completed torrents that are currently seeding.
- Table columns added, hidden by default: Upload Speed, Uploaded, Ratio, Peers ("12 of 87": connected of known). The Connections column shows connected peers for torrents. The Speed column shows download speed; a seeding row shows upload speed with an up-arrow glyph.
- Secondary line states: "Getting torrent information…", "Checking files… 42%", "Seeding — ratio 0.64", "No peers".
- Context menu additions for torrents: Stop Seeding / Start Seeding, Copy Magnet Link, Check Files (re-verify all pieces), Ask Trackers for More Peers.

### 10.3 Details popover for a torrent

- Progress with pieces map (the segment map canvas, pieces coalesced into at most 500 runs; colours for verified, downloading, missing, unwanted).
- Transfer: downloaded, uploaded, ratio, peers connected / seeds / known, availability.
- Files: outline with per-file progress, wanted checkbox, priority menu (changing these while running is allowed).
- Trackers: host only (never the full URL), status, next announce, peers; DHT and peer exchange rows with peer counts; "Private torrent" badge when applicable.
- Peers (disclosure): address, client name from peer id, progress, down and up rates, flags. At most 50 rows.
- Seeding policy control.

### 10.4 Settings > Torrents

Port (with "Randomise"), accept incoming connections, maximum peers per torrent and overall, DHT, peer exchange, upload limit, upload slots, default seeding policy, the limitation sentence from section 1, and the DHT privacy note.

### 10.5 Messages

| Code | Message |
|---|---|
| `unsafePath` | "This torrent contains file names MacDM can't save safely." |
| `invalidTorrent` | "This torrent file is damaged or not a torrent." |
| `v2Unsupported` | "This is a version 2 torrent, which MacDM can't download yet." |
| `noPeers` | "No one sharing this torrent could be reached." |
| `metadataTimeout` | "Couldn't get this torrent's information from other peers." |
| `filesMissing` | "The downloaded files were moved or deleted." |
| `portInUse` | "Port 51413 is in use. Incoming connections are off." |

---

## 11. Integration contract

```swift
public protocol TorrentDownloading: Sendable {
    func inspect(_ input: TorrentInput) async throws -> TorrentPreview     // .file(Data), .magnet(String)
    func start(_ job: Job, resume: Bool) -> AsyncStream<JobEvent>
    func pause(_ id: Job.ID) async                       // sends "stopped", checkpoints
    func cancel(_ id: Job.ID, deleteFiles: Bool) async
    func setFileSelection(_ id: Job.ID, _ files: [TorrentFile]) async
    func setSeeding(_ id: Job.ID, active: Bool) async
    func recheck(_ id: Job.ID) async
    func reannounce(_ id: Job.ID) async
    func torrentSnapshot(_ id: Job.ID) async -> TorrentProgress?
    func settingsDidChange() async
    func shutDown() async
}
```

- The queue routes `.torrent` jobs to this protocol exactly as it routes media jobs to `MediaDownloading`.
- Events: `.progress` with `JobProgress` (`segments` are piece runs, `connectionsActive` is connected peers, `sources` are trackers by host plus "DHT" and "Peer exchange"); `.finished` when wanted pieces are complete and files are renamed; `.failed`; `.paused`. Torrent-specific numbers (uploaded, ratio, peers, seeds, availability, per-file progress, tracker and peer rows) come from `torrentSnapshot`, polled by the app at 1 Hz for visible details only.
- `JobEvent` gains `.metadata(TorrentState)` so the queue can persist file lists when magnet metadata arrives.
- Torrent jobs in `completed` status with unmet seed policy are handed to `start(_, resume: true)` at launch without occupying a slot.

---

## 12. Order of work and what may be left out

Required for the milestone: sections 2 to 11 except web seeds.

May be deferred with a note in the report if time runs short, in this order: web seeds (BEP 19); IPv6 DHT; the Peers disclosure in the details popover; "Check Files".

---

## 13. Test infrastructure and acceptance

All tests run on loopback. No test contacts a public tracker, DHT router, or peer; the bootstrap router list is injected and empty in tests, and the loopback guard of spec/12 section 5.2 is extended to UDP and raw TCP made by this module.

`Tools/bttracker/tracker.py`: Python 3 standard library, HTTP and UDP tracker on port 0 with a JSON first line giving the ports; options to return failure, to return an interval, and to log announces as JSON lines. A test helper builds torrents from the deterministic content generator (single- and multi-file) and can run a scripted hostile peer.

| # | Case | Expectation |
|---|---|---|
| T1 | Bencode round trip and canonical cases | Equal; rejects leading zeros, `-0`, trailing data, depth over 100 |
| T2 | Bencode fuzz, 20,000 mutated inputs | No crash, no hang over 1 s |
| T3 | Metainfo: single, multi, `path.utf-8`, padding files, hybrid v1+v2 | Parsed; info-hash equals a precomputed value |
| T4 | Metainfo with `..`, absolute path, duplicate paths, 0 piece length, pieces length not a multiple of 20 | Rejected with the right error |
| T5 | Two in-process clients and the HTTP tracker: seeder and leecher, 64 MiB single file | Leecher completes; SHA-256 of the file matches; every piece verified |
| T6 | Same over the UDP tracker | Completes |
| T7 | Multi-file torrent with one file unwanted | Wanted files match; unwanted file not created; pad data removed on completion |
| T8 | One of 3 seeders sends corrupt blocks | Download completes correctly; the bad peer is banned after 3 strikes |
| T9 | Kill the leecher at about 40 percent, restart | Verified pieces are not downloaded again; file matches |
| T10 | Resume file deleted, files present | "Checking files" re-verifies and continues |
| T11 | Magnet with trackers: metadata fetched, then download | Completes; stored metainfo hashes to the info-hash |
| T12 | Magnet with no trackers, 3 in-process DHT nodes on loopback as bootstrap | Peers found through DHT; completes |
| T13 | Peer supplying wrong metadata | Discarded; peer struck; metadata obtained from another |
| T14 | Peer exchange: leecher knows only peer A, the seeder is known to A | Leecher learns the seeder through `ut_pex` and completes |
| T15 | Private torrent | No DHT traffic and no `ut_pex` for it (asserted on the wire) |
| T16 | Hostile peer script: oversize lengths, bad indexes, request floods, slow handshake, garbage after handshake | Disconnected within limits; no crash; memory stable |
| T17 | DHT packet fuzz, 20,000 packets | No crash; routing table invariants hold |
| T18 | Seeding to ratio 1.0 | Stops at ratio; `stopped` announced; `uploadedBytes` matches the leecher's download |
| T19 | Upload limit 256 KiB/s, download limit 1 MiB/s | Each within 10 percent over 10 s |
| T20 | Tracker failure and back-off with the manual clock | Announce times follow section 7 |
| T21 | Symbolic link placed at a file's path before start | Error; nothing written through the link |
| T22 | Duplicate add of the same info-hash with new trackers | One job; trackers merged |
| T23 | Queue integration with a fake torrent downloader | Routing, completion, seeding activity without a slot, schedule stop |
| T24 | Pause sends `stopped` and quits within 3 s when the tracker is unreachable | Yes |
