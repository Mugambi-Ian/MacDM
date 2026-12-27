# WP30 report — uTP and hole punching

## Built

| File in `MacDMTorrent` | What |
|---|---|
| `UTPPacket.swift` | Header, extensions, selective ACK bits |
| `LEDBAT.swift` | Congestion window |
| `UTPConnection.swift` | The protocol of one connection, without socket or clock |
| `UTPService.swift` | All connections on the torrent port, `UTPStream: ByteStream`, limits, timer |
| `TransportRace.swift` | uTP and TCP to one peer; `DialingWay` |
| `HolePunch.swift` | `ut_holepunch` as initiator, relay and target; `HolePunchLimiter` |

Test tools: `Tools/utp/utp.py`, a separate Python implementation, with `test_utp.py` run by
`scripts/test.sh`; `UTPReference` and `DatagramShim` in `MacDMTestSupport`. No new public symbol in
`MacDMTorrent`. Choices and deviations: `docs/questions/WP30.md`.

## Acceptance cases

| Case | State |
|---|---|
| T25 to T29, T50 | Pass. Several tests each, named with the case id, in `UTPTests`, `UTPNetworkTests`, `HolePunchTests` |

T26 runs twice: whole clients through the shim, and 12 seeded networks in made-up time across the end of
the sequence numbers. T28 uses made-up time only. T50 has a relay and two firewalled clients on real sockets.

## What checks what

| Verified against | What |
|---|---|
| `utp.py`, byte for byte | 200 packets of all types encoded; 200 damaged ones parsed |
| `utp.py`, live, both roles | Connecting, data both ways, gaps on both sides with selective ACKs, repetition, numbers that wrap around, FIN, RESET |
| Packets typed in by hand from BEP 29 and 55 | Header, extension chain, bit order, wrap-around, hole punch messages |
| Only code written here | LEDBAT, timeouts, window probes, packet sizes, the race of transports, relaying |

`utp.py` has the same author as the Swift code. A shared misreading of BEP 29 would not show. The number
of the first data packet, where the BEP and practice differ, was checked against summaries of the published
sources of two other clients.

## Edits in files of other packages

| File | Edit |
|---|---|
| `UDPPort.swift` | `rebind` does nothing when the port is right already; `openPort` |
| `DHTService.swift` | `nodePort` asks the socket |
| `EncryptedStream.swift` | `PeerDialer.utp` and `by:`; `DialedStream` is internal, keeps its connector, and can wait before the greeting |
| `Extensions.swift` | `PeerExtension.connectionFailed`; `addPeers(_:from:)` remembers who shared an address |
| `Peer.swift` | `KnownPeer.sharedBy`, `Peer.isPunched` |
| `PeerExchange.swift` | Sends the flags for encryption, uTP and hole punching |
| `SessionPeers.swift` | `connect(to:by:)` split off; `punch(to:)`; tells extensions of failed attempts; backstop 60 s |
| `TorrentClient.swift` | Makes the uTP service and registers hole punching; `routerMapped` is internal |
| `Harness.swift`, `DiscoveryTests.swift` | Test clients have uTP off unless asked; T14 expects the encryption flag |

## Not verified

- **No real third-party client, no real router or NAT, and no path other than loopback has been tried.**
- IPv6: only the packet layouts are tested.
- Routers that map the UDP port to another one: the relay passes on the port it sees, but only a shim that
  keeps ports was tried.
- The app does not use the torrent client yet, so nothing was checked by running it.

## Measured

Release build, 512 MiB, one seeder and one leecher in one process, no encryption, while other builds
kept the load above 80. uTP: 9.1 s of processor time for both ends, 32 MiB/s. TCP right after it: 2.4 s,
127 MiB/s. The rates say little because of the load. Repeat with `MACDM_TORRENT_BENCH=512` and
`--filter utpThroughput`.
