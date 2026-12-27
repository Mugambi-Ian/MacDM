# WP33 report: protocol completeness

Spec/13 sections 20.1 (web seeds), 20.2 (fast extension), 20.3 (local discovery), 20.5 (IPv6), 20.6 (BEP 42,
21, 40), 20.7 (scrape, tracker list). Hole punching (20.4) was there already. Contract changes are in
`contract-changes.md`, decisions and questions in `questions/WP33.md`.

**No real tracker, web server, peer, router, IPv6 network or other BitTorrent client has been tried.**
Everything ran on loopback or in memory.

## What there is now

| Part | Where | Notes |
|---|---|---|
| Web seeds | `WebSeeds`, `WebSeedAddresses`; `EngineWebSeeds` in `MacDMQueue` | Whole pieces in ranges of up to 1 MiB, at most 4 connections each, into the same picker, limits and hash checks as peers. Versions 1, 2 and hybrid |
| Fast extension | `FastExtension`, `AllowedFast` | All five messages; `suggest` is never sent |
| Local discovery | `LocalDiscovery`, `LiveMulticast` | IPv4 and IPv6 groups. Without a multicast channel when only this Mac may be reached |
| IPv6 | `UDPPort`, `DHTService`, trackers, peer exchange | A second DHT node with its own table and file, `want`, `nodes6`, `peers6`, `ipv6=` |
| Node ids | `ExternalAddress` | Majority of 10 votes; the table prefers ids that fit |
| Upload-only, priority | `SessionPeers`, `PeerPriority` | |
| Scrape, tracker list | `Scrape`, `TrackerSchedule`, `setTrackers` | At most every 15 minutes; private torrents refuse changes |
| Inspector data | `TorrentDetails.swift` | Peer source, comment, creator, date, exact bitfield, pieces in progress, availability, web seeds |

### Version 2 and hybrid torrents

Scrapes ask for both hashes at once. A removed tracker is told `stopped` for each hash it knows. Allowed-fast
sets come from the hash of the connection. Web seed addresses follow the file tree, without its gaps.

## A defect found on the way

`completed` was announced twice when a torrent stopped while its first `completed` was still unanswered
(`started, completed, completed, stopped` in `T5`). The reading was checked in the code first and
reproduced by a test that failed before the fix. It is now said once. `started` does not have the same fault.

## Acceptance

| Case | Test | Shows |
|---|---|---|
| T46 | `T46_*` in `WebSeedTests` | Single and multi-file, versions 1, 2, hybrid, padded; no peers; hash matches; no byte fetched twice (single file) |
| T47 | `T47_wrongBytes` | Dropped after 3 wrong pieces, nothing accepted, completes from a peer; versions 1, 2, hybrid |
| T48 | `T48_*` in `FastExtensionTests`, `StandardsTests` | Refused blocks go to another peer with the clock standing still; choked peers get their set |
| T49 | `T49_*` in `LocalDiscoveryTests` | With a multicast group in memory. Private torrents send nothing |
| T51 | `T51_*` in `IPv6Tests` | Transfer over `::1` by HTTP and UDP tracker, by uTP alone, and by `added6` |
| T52 | `T52_*` | Magnet through three IPv6 nodes; from the IPv4 DHT into the IPv6 one |
| T53 | `T53_*` in `StandardsTests` | |
| T54 | `T54_*` in `TrackerListTests` | HTTP and UDP; a scrape is no announce; hybrid |
| T55 | `T55_*` | Add, remove, reorder while running and across a restart; private refused |

Servers that ignore ranges, answer 200 or a shifted range, 403, 404, or have another size are dropped after at
most two requests. Redirects, a first 500, and a limit of one connection are coped with.

## Against what it was checked

- **Published numbers:** BEP 42 table, CRC-32C check value, BEP 6 allowed-fast example, BEP 40 examples. The
  messages of BEP 6 and BEP 14 against bytes typed from the standards.
- **The repository's own independent tools:** web seeds against `rangeserver.py`, scrape and `peers6` against
  `tracker.py` (whose scrape and IPv6 parts are new here), torrents from the test encoder, `ScriptedPeer`.
- **Only against this code:** the IPv6 DHT, `added6`, upload-only, uTP over IPv6, local discovery between two
  clients.

## For the integrator

1. `App/MacDM/Model/Live/CoreStack.swift`: give the torrent client its web seeds. Without this they are not used.

   ```swift
   var environment = TorrentEnvironment(…)            // as now
   environment.webSeeds = EngineWebSeeds(engine: DownloadEngine(environment: engineEnvironment))
   ```

   `engineEnvironment` is the one of the main engine, but the engine must be a **second one on which
   `setLimits` is never called**: the queue gives the main one 1 byte/s while only torrents run.
2. `QueueController` and `QueueFacade`: pass `setTrackers` and `trackerAddresses` through. For a torrent that is
   not running (`.notActive`) change `Job.torrent` with `TorrentState.setTrackers`. The change of a running one
   comes back as `.metadata`.
3. Settings: a switch for `torrentLSDEnabled`. Inspector: the new values of `TorrentProgress`.
4. `comment` and `creator` are text by strangers: show them as plain text.

## Not verified

- `LiveMulticast` has never sent or received a packet: tests must not. The sockets, the macOS question about
  the local network, and discovery by other clients need a try on a real network.
- IPv6 beyond `::1`, `AAAA` records of routers, change of address.
- Web seeds over HTTPS, through a proxy, and against real mirrors.
- A web seed redirect to a local address is refused only after the engine has followed it.
- The app was built by `scripts/test.sh` but not launched by hand, and nothing in it uses the new parts yet.
