# WP26 report — torrent core

## Built

- `MacDMTorrent`: bencode, metainfo, magnet links, storage, resume file and "Check Files", peer
  protocol, picker, choking, rate limits, listener, HTTP and UDP trackers, seeding, `TorrentClient`.
- `Tools/bttracker/tracker.py` with `test_tracker.py`, now run by `scripts/test.sh`.
- `MacDMTestSupport`: `TorrentTracker`, `TorrentFixture`, `ScriptedPeer`, `ScriptedSeeder`,
  `LoopbackGuard.allows(host:)`.

Contract changes and edits in other modules: `docs/contract-changes.md`. Choices and deviations:
`docs/questions/WP26.md`.

## Acceptance cases

All are Swift Testing tests in `MacDMTorrentTests`, over real loopback sockets where there is a network.

| Case | State |
|---|---|
| T1 to T10, T16, T18, T19, T21 | Pass |
| T20 | Pass: schedule alone, session with the manual clock, UDP retransmission |
| T24 | Pass. The unreachable tracker is a fake that never answers; the wait was between 2.5 and 3.5 s, as asserted |
| T11 to T15, T17 | Not written: WP27. Fakes exercise the hooks for metadata, peer sources, and private torrents |
| T22, T23 | Not written: WP28 |

T9 simulates the kill inside the process (`abandon()`, debug builds only); no process is killed.

## Where later packages plug in

| Seam | Where |
|---|---|
| Byte stream, connection factory | `ByteStream`, `StreamConnecting` in `Transport.swift` |
| UDP socket on the torrent port | `UDPPort`, `DatagramHandler`; `TorrentClient.udp`, closed until a handler registers |
| Hashing | `PieceVerifying`, `HashQueue` in `PieceVerifier.swift` |
| v1, v2 and hybrid hashes | `InfoHash` in `Hashes.swift`. The client still makes v1 only |
| Piece selection | `PieceSelecting`; `TorrentEnvironment.strategy` |
| Limits per session | `SessionLimits` in `TokenBucket.swift` |
| Path mapping | `FileLayout`; one `pwrite` per file a piece touches |
| Caches | 128 MiB of unfinished pieces (`PiecePicker.cacheLimit`), 16 MiB of reads (`TorrentStorage`) |
| Peer and tracker details | `TorrentProgress.peers` (all of them) and `.trackers` |
| Listening and announced port | `PortStatus` in `Connections.swift`; nothing sets `mapped` yet |
| Reserved bits, extension handshake | `PeerCapabilities`; `PeerExtension`, `MetadataFetching`, `PeerSourcing` in `Extensions.swift`, registered in `TorrentEnvironment` |
| Sources that are not peers (web seeds) | The picker knows sources only by `SourceID` and a bitfield. The session has no call to add one yet |

## Measured

- Release build, 1 GiB, one seeder and one leecher in one process over loopback, two runs: 547 and
  555 MiB/s, 4.8 and 4.7 s of processor time for both ends. Repeat with `MACDM_TORRENT_BENCH=1024`.
- Encoding a resume record of 50,000 pieces and 200 peers takes under 10 ms in a debug build
  (asserted). Writing and `fsync` run on the storage queue and were not timed.

## Not verified

- 200 connected peers within one core: not measured.
- No contact with real trackers, real peers, or other clients. HTTPS trackers and IPv6 peers: code
  only. The live network policy: only its address rules are tested.
- The 4-minute silence limit is tested; the 60 s block timeout and the 1, 5, 30 minute peer back-off
  have no test of their own.
- A full disk and a disk that is removed while running: not tested.
- Nothing is wired: the queue fails a torrent job with `torrentNotWired` until WP28.
