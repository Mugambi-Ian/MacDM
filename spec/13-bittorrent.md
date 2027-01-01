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
| Web seeds | BEP 19 | Fetched with ranged HTTP requests (section 20.1) |
| Incoming connections | | Listener on a configurable TCP port; works when the port is reachable |
| Seeding | | While downloading, and after completion per section 9 |

### Added on the owner's instruction (2026-12-27, second change)

These were first listed as unsupported. They are now in scope and specified in sections 14 to 18:

| Area | Standard | Section |
|---|---|---|
| uTP transport | BEP 29 | 14 |
| Protocol encryption | Message Stream Encryption / Protocol Encryption | 15 |
| Automatic port forwarding | NAT-PMP (RFC 6886), PCP (RFC 6887), UPnP IGD | 16 |
| Version 2 and hybrid torrents | BEP 52 | 17 |
| Torrent search | Torznab-style search sources the owner adds | 18 |

### First-class client requirements (owner's instruction, 2026-12-27, third change)

The owner wants a torrent client on a par with the best desktop clients, not a basic add-on. Section 20 adds the remaining features of such a client. Everything in this file is required. Nothing may be deferred or left as a stub; a requirement an agent cannot meet is reported as not done, never silently skipped.

### Not supported

- A built-in list of search sites, or scraping of web pages. Search works only against sources the owner adds (section 18).
- Peer country flags (would need a bundled location database).
- BitTorrent over I2P or Tor.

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
| `torrentEncryption` | `.prefer` | `.prefer`, `.require`, `.off` (section 15) |
| `torrentUTPEnabled` | true | Section 14 |
| `torrentPortForwarding` | true | Section 16 |
| `searchSources` | empty | Section 18 |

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

1. Parse `xt=urn:btih:<40 hex | 32 base32>` (required), `dn` (display name until metadata arrives), every `tr` (trackers, one tier each), `ws` (web seeds), `x.pe` (peer addresses). Other parameters are ignored. `urn:btmh:1220<64 hex>` is a version 2 info-hash (section 17); a magnet may carry both.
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

Port (with "Randomise"), accept incoming connections, forward the port automatically (with the current status: "Forwarded by your router (NAT-PMP)", "Not forwarded"), encryption (Prefer / Require / Off), uTP, maximum peers per torrent and overall, DHT, peer exchange, upload limit, upload slots, default seeding policy, and the DHT privacy note. Search sources are managed in their own Settings tab (section 18).

### 10.5 Messages

| Code | Message |
|---|---|
| `unsafePath` | "This torrent contains file names MacDM can't save safely." |
| `invalidTorrent` | "This torrent file is damaged or not a torrent." |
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

## 12. Order of work

Nothing is optional. The order is: core (sections 3 to 7, 9, 11); DHT, magnets, peer exchange (8); encryption and port forwarding (15, 16); uTP and hole punching (14, 20.4); version 2 (17); protocol completeness (20.1 to 20.3, 20.5 to 20.8); client features (20.9 to 20.17); user interface (10, 20.18); search (18); performance work (20.19).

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

---

## 14. uTP (BEP 29)

1. uTP runs over the same UDP port as the DHT. One UDP socket owner (`UDPMultiplexer`) in the torrent module receives all datagrams on `torrentPort` and routes them: bencoded dictionaries (first byte `d`) to the DHT, packets with a valid uTP version-1 header to uTP, UDP tracker replies arrive on their own ephemeral sockets and are not multiplexed.
2. Implement the full packet set: `ST_SYN`, `ST_STATE`, `ST_DATA`, `ST_FIN`, `ST_RESET`; connection ids; sequence and ack numbers with wrap-around; selective ACK extension; retransmission with timeout computed from round-trip time and variance (minimum 500 ms); fast retransmit on 3 duplicate acks; packet size starting at 1,400 bytes payload budget with halving on repeated loss down to 150.
3. Congestion control: LEDBAT with a 100 ms target delay, base-delay history of 13 one-minute minima, window gain of 3,000 bytes per round trip, window never below one packet; window halves on loss at most once per round trip.
   Slow start (integrator-approved addition, 2026-12-27): a new connection first grows its window by every byte acknowledged, so that it doubles each round trip, while the window is what limits sending. This ends for good at the first loss, or when the queueing delay reaches the 100 ms target; LEDBAT takes over from the window reached. After a timeout, which puts the window back to one packet, it grows the same way up to half of the window before the timeout.
4. Each uTP connection presents the same byte-stream interface as a TCP peer connection, so the peer protocol and encryption layers are unaware of the transport.
5. Outgoing connections: when `torrentUTPEnabled` is on, try uTP and TCP to a peer together and keep whichever completes the handshake first, closing the other. Peers learned with a uTP-capable flag (peer exchange flag `0x04`) are tried over uTP first.
6. Incoming uTP connections are accepted under the same limits as incoming TCP (section 6 item 10).
7. Limits: at most 2,000 buffered out-of-order packets per connection; receive window advertised honestly and enforced on send; a connection with no ack for 60 s is reset; malformed packets are dropped silently; a reset must carry a matching connection id.

## 15. Protocol encryption (MSE/PE)

1. Implements Message Stream Encryption as deployed by mainstream clients: Diffie-Hellman key exchange with the standard 768-bit prime and generator 2, random padding of 0 to 512 bytes, the `req1`/`req2`/`req3` SHA-1 synchronisation hashes over the shared secret and the info-hash (the stream key `SKEY`), RC4 with the first 1,024 bytes of each key stream discarded, the verification constant, and the `crypto_provide` / `crypto_select` negotiation.
2. Offered methods: RC4 (`0x02`) preferred; plaintext-after-handshake (`0x01`) accepted when the setting is `.prefer`, refused when `.require`.
3. `torrentEncryption`:

| Value | Outgoing | Incoming |
|---|---|---|
| `.prefer` (default) | Try encrypted first; on failure retry the same peer in plaintext once | Accept both |
| `.require` | Encrypted only | Encrypted only; plaintext handshakes are closed |
| `.off` | Plaintext only | Plaintext only |

4. Incoming detection: if the first 20 bytes are not `\x13BitTorrent protocol`, treat the stream as an MSE handshake and resynchronise within the 628-byte limit; the `SKEY` is found by testing the `req2`/`req3` value against each active torrent's info-hash.
5. Cryptography uses only system frameworks: RC4 through CommonCrypto, SHA-1 through CryptoKit. The 768-bit modular exponentiation is implemented in the module with fixed-width limb arithmetic and tested against known vectors; private exponents are 160 random bits from `SecRandomCopyBytes`.
6. This is obfuscation against traffic shaping, not confidentiality or authentication. The Settings help text says so: "Encryption hides torrent traffic from simple filtering. It does not make downloads anonymous."
7. Works over both TCP and uTP. Never applied to tracker or DHT traffic.

## 16. Automatic port forwarding

When `torrentPortForwarding` and `torrentListenEnabled` are on, MacDM asks the router to forward `torrentPort` for TCP and UDP.

1. Order: PCP (RFC 6887) and NAT-PMP (RFC 6886) to the default gateway on UDP 5351, tried first; if neither answers within 2 s, UPnP IGD.
2. Gateway address from the system routing table (`sysctl` route dump or `SCDynamicStore` global IPv4 state); never from untrusted input.
3. NAT-PMP / PCP: request mappings with a 2-hour lifetime, renew at half-life, honour the returned external port (if the router assigns a different external port, announce that port to trackers and the DHT), learn the external address.
4. UPnP: SSDP `M-SEARCH` for `urn:schemas-upnp-org:device:InternetGatewayDevice:1` and `:2` on 239.255.255.250:1900; fetch the device description only from the address that answered and only from a private-range address on the local subnet; response limit 256 KiB; XML parsed with external entities off; `AddPortMapping` on `WANIPConnection` or `WANPPPConnection` with lease 7,200 s (retry with 0 if the router rejects leases); `DeletePortMapping` on quit.
5. Mappings are removed on quit, when the setting is turned off, and when the port changes (3 s limit so quitting is not held up).
6. Re-run on network change (path monitor) and after wake.
7. Status is exposed for Settings (method, external port, external address, last error). Failure is not an error state for the app: incoming connections simply may not arrive.
8. Info.plist gains `NSLocalNetworkUsageDescription`: "MacDM asks your router to forward a port so other BitTorrent users can connect to you." macOS may show its local-network permission prompt the first time; if the owner declines, port forwarding reports "Not allowed" and nothing else is affected.
9. Nothing here contacts any host outside the local network.

## 17. Version 2 and hybrid torrents (BEP 52)

1. Metainfo: `meta version` 2, `file tree` (nested dictionaries with `length` and `pieces root`), top-level `piece layers`, files aligned to piece boundaries; piece length a power of two of at least 16 KiB.
2. Info-hashes: version 2 is SHA-256 of the raw `info` bytes (32 bytes). Trackers, the DHT, and the handshake use it truncated to 20 bytes. A hybrid torrent has both a version 1 and a version 2 info-hash and is announced under both; peers from either swarm are used, with each connection speaking the version of the hash in its handshake. `TorrentState` gains `infoHashV2: String?` (64 hex) and `metaVersion`.
3. Verification: per-file Merkle trees of SHA-256 over 16 KiB blocks, zero-padded to a power of two. Each piece is verified against the piece layer for its file; each block can be verified individually once its uncle hashes are known. A file no larger than one piece is verified against its `pieces root` directly. In a hybrid torrent, a piece counts as verified only when both the SHA-1 piece hash and the SHA-256 tree agree; if they disagree the torrent is failed as inconsistent (`.hybridMismatch`), since that indicates a malicious torrent.
4. Messages: `hash request` (21), `hashes` (22), `hash reject` (23), with the reserved bit that advertises version 2 support. Proof layers received are verified up to the known root before use; requests are bounded (at most 512 hashes per request served or accepted).
5. Magnets: `xt=urn:btmh:1220<64 hex>`; metadata exchange delivers the `info` dictionary, and piece layers are then fetched with hash requests.
6. Padding files of hybrid torrents are never written to disk.
7. Path-safety rules of section 4 apply to `file tree` keys.

## 18. Torrent search

MacDM searches only the sources the owner adds. It ships with no sources, no list of sites, and no scraping of web pages.

1. A source is a Torznab-compatible search address (the API offered by self-hosted indexer managers and by some trackers): base URL, optional API key (kept in the secret store), display name, enabled flag. Sources are added in Settings > Search with a "Test" button that calls the capabilities endpoint (`?t=caps`).
2. A search calls `?t=search&q=<query>` (plus `&apikey=` when set, sent only to that source's own host over https; `http` is allowed only for loopback and private addresses) on every enabled source in parallel, 15 s timeout, response limit 5 MiB, redirects not followed across hosts.
3. Results are RSS items with Torznab attributes; fields used: title, size, publication date, seeders, leechers (or peers), category, info-hash, magnet URI, and the enclosure or link to a `.torrent`. Items without a magnet or torrent link are dropped. Duplicates across sources are merged by info-hash, keeping the highest seeder count and listing all sources.
4. UI: a "Search" item at the top of the sidebar opens a search view in the detail area: query field, results table (Name, Size, Seeders, Leechers, Age, Source), sortable, default by seeders; double-click or "Download" adds the result through the normal torrent Add sheet (or immediately with Option). With no sources configured, the view shows an empty state explaining how to add one in Settings.
5. Queries are sent only to configured sources and are not logged. Search history is not kept. API keys never appear in logs, diagnostics, or error messages (errors show the source's display name).
6. The XML parser is the hardened one used for feeds (no external entities, size limits).

## 19. Additional acceptance cases

| # | Case | Expectation |
|---|---|---|
| T25 | uTP loopback transfer between two clients with TCP disabled, 64 MiB | Completes; hash matches |
| T26 | uTP under injected loss (5 percent), reordering, and duplication, through a test datagram shim | Completes; hash matches; no unbounded buffering |
| T27 | uTP sequence wrap-around and selective ACK unit tests | Pass against hand-built packet traces |
| T28 | LEDBAT with injected delay | Window shrinks when delay exceeds target, grows when below |
| T29 | uTP packet fuzz, 20,000 datagrams | No crash; no state for unknown connection ids |
| T30 | MSE: both ends `.require` | Encrypted transfer completes; a packet capture shim sees no plaintext handshake string |
| T31 | MSE: `.require` meets `.off` | No connection; clean failure |
| T32 | MSE: `.prefer` meets `.off` | Falls back to plaintext; completes |
| T33 | DH and RC4 against known vectors; modular exponentiation against 200 random cases cross-checked with Python | Equal |
| T34 | MSE handshake fuzz and oversized padding | Closed within limits |
| T35 | NAT-PMP and PCP against a scripted loopback gateway | Mapping requested, renewed at half-life (manual clock), removed on shutdown; different external port honoured |
| T36 | UPnP against a scripted loopback SSDP responder and SOAP endpoint | Add and delete called with the right arguments; description from a non-local address refused |
| T37 | Version 2 torrent built by the test helper, two clients | Completes; every file's Merkle root matches |
| T38 | Hybrid torrent: one version 1-only peer and one version 2 peer | Both used; file matches |
| T39 | Hybrid torrent whose two hash sets disagree | `.hybridMismatch` |
| T40 | Corrupt block in a version 2 swarm | Detected by block proof; peer struck |
| T41 | `urn:btmh:` magnet | Metadata then piece layers fetched; completes |
| T42 | Merkle proof fuzz | No crash; invalid proofs rejected |
| T43 | Search against a scripted Torznab source on loopback: caps, search, API key, malformed XML, oversize, redirect to another host | Results parsed; key sent only to the source; failures reported by display name |
| T44 | Two sources returning the same info-hash | One merged row |
| T45 | No sources configured | Empty state; no network request |

---

## 20. First-class client requirements

### 20.1 Web seeds (BEP 19)

`url-list` in the metainfo and `ws` in magnets. Each web seed is treated as a peer that has every piece and is never choked: whole pieces are fetched with ranged HTTP requests (multi-file torrents map piece ranges onto per-file URLs under the base URL), verified like any piece, and a seed that returns wrong data 3 times, a non-ranged response, or a wrong length is dropped for the session. At most 4 connections per web seed. Web seeds are used alongside peers, preferring pieces that peers lack. Download from web seeds is charged to the same limiters.

### 20.2 Fast extension (BEP 6)

`have all`, `have none`, `suggest piece`, `reject request`, `allowed fast`. Rejected requests are released immediately instead of waiting for a timeout. The allowed-fast set is computed as specified and served to choked peers.

### 20.3 Local peer discovery (BEP 14)

Multicast announces on 239.192.152.143:6771 and `[ff15::efc0:988f]:6771` for non-private torrents, every 5 minutes and on start; a random cookie filters MacDM's own announces; at most one announce per torrent per minute; peers found are tried first because they are on the local network. Setting `torrentLSDEnabled` (default on). Covered by the local-network permission of section 16.

### 20.4 Hole punching (BEP 55)

`ut_holepunch` over uTP: rendezvous, connect, and error messages, acting both as initiator and as relay for peers that both advertise support. Used when a direct connection to a peer learned through peer exchange fails and a connected peer shares it. Never relays for private torrents' peers to peers outside that torrent.

### 20.5 IPv6

Dual-stack TCP listener and uTP; `peers6` in tracker responses and `ipv6` announce parameter; IPv6 peers in peer exchange (`added6`, `dropped6`); an IPv6 DHT (BEP 32) with its own routing table and `nodes6`, `want` handling, and bootstrap from the same routers' AAAA records.

### 20.6 DHT hardening (BEP 42) and good citizenship

Node id derived from the external IP address as specified once the external address is known (from `ip` fields in responses, with a majority vote of 10); the routing table prefers nodes whose ids pass the check. Upload-only state (BEP 21) is advertised when seeding. Canonical peer priority (BEP 40) orders connection attempts. The client answers `ut_metadata` requests for torrents it has complete metadata for (never for private torrents to peers not in the swarm).

### 20.7 Trackers: scrape and management

Tracker scrape (BEP 48, HTTP and UDP) to show seeds and leechers per tracker without announcing, at most every 15 minutes per tracker. The owner can add, remove, and reorder trackers on a non-private torrent, force a re-announce, and copy a tracker address (the only place a full tracker URL is shown, behind an explicit "Show Address").

### 20.8 Super-seeding (BEP 16)

Per-torrent option when seeding as the only complete source: advertise no pieces, reveal each piece to one peer at a time, and reveal another only after a different peer reports the previous one. Turns itself off when another seed appears.

### 20.9 Download order

Per torrent: "Download in order" (sequential pieces, for watching while downloading), and "First and last pieces first" (so media players can open a file early). Both combine with file priorities. Rarest-first remains the default.

### 20.10 Per-torrent limits

Download limit, upload limit, maximum peers, and upload slots per torrent, each overriding the global value when set. Exempt-from-global-limit flag per torrent.

### 20.11 Queueing

Settings `torrentMaxActiveDownloads` (default 5), `torrentMaxActiveSeeds` (default 10), `torrentMaxActive` (default 15); 0 means unlimited. Torrents beyond the limits wait as `queued` (downloads) or with seeding activity "Queued for seeding". A torrent transferring under 2 KiB/s for 60 s is "slow" and does not count against the limits when `torrentIgnoreSlow` is on (default on). "Force Start" ignores the limits. `maxRunningJobs` (spec/04) counts HTTP and media jobs only; torrents use these limits.

### 20.12 Storage operations

- **Set Location…**: move a torrent's data to another folder (copy, verify sizes, then delete the source; atomic rename when on the same volume) while keeping it seeding.
- **Rename**: the torrent's top-level name and any file inside it, on disk and in the stored mapping, without breaking seeding.
- **Check Files**: full re-verification with progress; required, with pause and cancel.
- **Pre-allocation** setting: sparse (default) or full (`F_PREALLOCATE`).
- **Missing files**: detected at start and on read errors; the torrent stops with `filesMissing` and offers "Locate…" and "Download Again".
- **Remove**: "Remove", "Remove and Delete Data…" (moves payload to the Trash).
- Incomplete files carry no special extension inside the part directory; an optional setting appends `.part` to unfinished files of a multi-file torrent.

### 20.13 Creating torrents

File > "Create Torrent…": choose a file or folder; piece size automatic (target 1,000 to 2,000 pieces, 16 KiB to 16 MiB) or chosen; format version 1, version 2, or hybrid (default hybrid); trackers (one per line, blank line separates tiers); web seeds; private flag; comment; source tag; "Start seeding" (default on). Hashing runs in parallel on all cores with progress and cancel. Hidden files (`.DS_Store`, names starting with `._`) are excluded by default. Output is a `.torrent` file at a chosen location and, optionally, the magnet link on the pasteboard. `macdm-cli torrent create` offers the same from the command line.

### 20.14 Watch folder

Setting `torrentWatchFolder` (off by default): `.torrent` files appearing in the folder are added with default options (through `DispatchSource` file-system events plus a scan at launch), then moved into an `Added` subfolder or deleted, per a setting. Files that fail to parse are left in place and reported once.

### 20.15 Blocklist and banned peers

An IP blocklist the owner supplies as a file (P2P plain-text ranges, CIDR lines, or gzip of either; up to 500,000 ranges, stored as a sorted interval table). Optionally a URL the owner enters from which to refresh it weekly; MacDM ships with no list and no default URL. Blocked addresses are never connected to and incoming connections from them are closed. The session ban list (peers struck out) is visible in Settings with "Unban".

### 20.16 Proxy

When `Settings.proxy` is a SOCKS5 proxy and `torrentUseProxy` is on: tracker HTTP(S) requests and TCP peer connections go through it (SOCKS5 CONNECT with user-name/password authentication from the secret store; host names resolved by the proxy). Because UDP would bypass the proxy, uTP, the DHT, UDP trackers, local peer discovery, and port forwarding are turned off while it is on, and the listener is closed. Settings states this in one sentence. An HTTP proxy is used for tracker HTTP(S) requests only, and peers connect directly, with a warning saying so.

### 20.17 Statistics

All-time and session totals: downloaded, uploaded, ratio, time active, torrents added, torrents completed. Kept in `torrent-stats.json`. Shown in Settings > Torrents > Statistics with "Reset".

### 20.18 User interface for a first-class client

Decision D7 (details in a popover) remains for ordinary downloads. For torrents, Get Info opens an inspector window (one reusable window that follows the selection, resizable, remembers its size and tab) with tabs:

| Tab | Contents |
|---|---|
| General | Progress, pieces map, status, sizes, ratio, time active, time seeding, added and completed dates, info-hashes (v1, v2), comment, creator, creation date, private badge, save location with "Set Location…", download order options, seeding policy, super-seeding, per-torrent limits |
| Trackers | Table: host, tier, status, seeds, leechers, last announce, next announce, last error; DHT, peer exchange, and local discovery rows; buttons Add…, Remove, Force Re-announce, Show Address |
| Peers | Table: address, port, client, flags (standard letter flags with a legend), connection type (TCP, uTP), encrypted, progress, down rate, up rate, downloaded, uploaded; context menu Ban Peer, Copy Address, Add Peer…; updates at 1 Hz; all connected peers shown in a virtualised table |
| Files | Outline: name, size, progress, priority, wanted; multi-select; context menu Open, Show in Finder, Rename…, priority, Don't Download; search field for large torrents |
| Pieces | Piece map at one cell per piece for torrents up to 20,000 pieces (coalesced above that), availability bar, pieces in progress list |
| Speed | Chart of download and upload rate over the last 30 minutes |

Main window additions beyond section 10.2: columns Seeds, Peers, Availability, Ratio, Uploaded, Upload Speed, Upload Limit, Download Limit, Tracker (host), Completed On, all available in the Columns menu; a "Torrents" group in the sidebar under Library with Downloading, Seeding, Paused, Failed; context-menu items Force Start, Download in Order, Super Seeding, Limit ▸, Copy Magnet Link, Copy Info Hash, Open Torrent Info. Moving and renaming a torrent are "Move To…" and "Rename…" of the main menu, which serve every kind of download (spec/05 section 3.2.1).

Sheets: Add Torrent (section 10.1) gains download order options, "Skip hash check" (for data already on disk), and "Add to top of queue"; Create Torrent (20.13); Add Peer; Add Trackers; Set Location progress.

Menu bar panel: total upload speed next to download speed, and seeding count.

Settings > Torrents is organised in groups: Connection (port, random port, forwarding status, incoming, encryption, uTP, proxy use), Discovery (DHT, peer exchange, local discovery), Limits (peers, slots, upload limit, queue limits, ignore slow), Seeding (default policy, super-seeding default off), Files (pre-allocation, `.part` suffix, watch folder), Privacy (blocklist, banned peers), Statistics.

### 20.19 Performance

| Measure | Requirement |
|---|---|
| Loopback transfer, two clients, 1 GiB, version 1, 4 MiB pieces | At least 150 MiB/s in a release build |
| Piece verification | SHA-1 and SHA-256 hashing on a concurrent queue using all performance cores; never on a network queue |
| Disk writes | Blocks buffered per piece and written with one `pwrite` per piece (or `pwritev`), with a write cache bounded to 64 MiB; reads for upload through a bounded read cache |
| 200 connected peers on one torrent (scripted loopback peers) | CPU under 100 percent of one core at 20 MiB/s aggregate; memory under 200 MB |
| 50 active torrents with 20 peers each (scripted) | No timer storm: timers are coalesced to at most 4 wake-ups per second per torrent when idle |
| Add a torrent with 100,000 files or 50,000 pieces | Parsed and listed in under 2 s; UI stays responsive |
| Recheck | At least 500 MiB/s on this Mac's internal disk for version 1 |
| Resume data save | Never blocks the network path; under 10 ms for a 50,000-piece torrent |

Real-swarm check (final review only, never in automated tests, and only with the owner's go-ahead because it contacts public hosts): download one large, freely licensed, well-seeded public torrent of the owner's choice and record time to first byte, peak and average speed, peer count by transport and encryption, and whether incoming connections arrived. The result is reported as measured, with no claim about parity with other clients unless one is run side by side.

## 21. Acceptance cases for section 20

| # | Case | Expectation |
|---|---|---|
| T46 | Web seed only (no peers), single- and multi-file, served by the range server | Completes; hash matches |
| T47 | Web seed returning wrong bytes | Dropped after 3 failures; completes from a peer |
| T48 | Fast extension: `have all`, reject, allowed fast between two clients | Rejected requests re-issued at once; choked peer downloads its allowed-fast pieces |
| T49 | Local peer discovery between two clients with no tracker (multicast on loopback or the test shim) | Find each other; private torrent sends no announce |
| T50 | Hole punching through a relay peer with a shim that blocks direct first contact | Connection established via rendezvous |
| T51 | IPv6: transfer over `::1`; `peers6`; `added6` in peer exchange | Completes |
| T52 | IPv6 DHT with 3 loopback nodes | Peers found |
| T53 | BEP 42 node id for known address vectors | Matches the published test vectors |
| T54 | Scrape over HTTP and UDP | Counts shown; no announce sent by scrape |
| T55 | Tracker add, remove, reorder; private torrent | Applied; refused for private |
| T56 | Super-seeding with 3 leechers | Each piece revealed to one peer first; all complete; turns off when a second seed appears |
| T57 | Sequential and first/last-piece order | Piece completion order follows the option |
| T58 | Per-torrent limits and exemption from the global limit | Each within 10 percent |
| T59 | Queue limits with 8 torrents, slow-torrent rule, Force Start | Active counts as specified (manual clock) |
| T60 | Set Location to another volume (disk image) while seeding | Data moved and verified; seeding continues; source removed |
| T61 | Rename a file and the top-level name | On disk and still seeding; a leecher completes |
| T62 | Check Files after flipping one byte | That piece marked missing and downloaded again |
| T63 | Missing files at start | `filesMissing`; "Locate…" resumes |
| T64 | Create version 1, version 2, and hybrid torrents from a folder; reparse; seed to a leecher | Info-hashes stable across two runs; leecher completes; version 1 info-hash equals an independent Python reference for the same input |
| T65 | Watch folder: valid and invalid files | Valid one added and moved; invalid left and reported once |
| T66 | Blocklist with ranges covering a loopback alias address | No connection to or from it; parse 500,000 ranges under 1 s |
| T67 | SOCKS5 proxy (scripted loopback proxy) with authentication | Trackers and peers go through it; no UDP sent; listener closed |
| T68 | Statistics across a restart | Totals persist; reset works |
| T69 | Performance table of 20.19 | Each measured in a release build and reported with the number; tagged `.slow` |
| T70 | Inspector window model tests: peers, trackers, files, pieces tables from scripted snapshots; 5,000 peers rows; 100,000 files | Correct and responsive (model-level timing) |
