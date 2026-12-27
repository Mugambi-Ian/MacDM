# WP27 report — DHT, magnet links, peer exchange

## Built

- DHT (BEP 5): `DHTIdentifier`, `DHTMessage`, `DHTRoutingTable`, `DHTLookup`, `DHTStore` (tokens, stored
  peers, query limits, `dht.dat`), `DHTNode` (the protocol, no socket or clock), `DHTService` (port,
  lifetime, routers, saving).
- `MetadataExchange` (BEP 9), fetching and serving. `PeerExchange` (BEP 11).
- `ClientIdentity`: the version once. The peer id is now `-MD1000-`; spec/13 section 6 still says `-MD0100-`.
- `MacDMTestSupport/TorrentDiscovery.swift`: `ScriptedNode`, `ScriptedMetadataPeer`.

All three are on by default in `TorrentEnvironment`; `torrentDHTEnabled` and `torrentPEXEnabled` switch
them while running. Choices and deviations: `docs/questions/WP27.md`.

## Acceptance cases

| Case | State |
|---|---|
| T11, T12, T13, T14, T15 | Pass, `DiscoveryTests`, real loopback sockets |
| T17 | Pass, `DHTTests`, 20,000 packets handed to a node in process |

`noTestCanReachAPublicRouter` shows that the router list is empty under a loopback policy, and that
routers forced in are refused before their names are looked up.

## Edits in WP26's files

| File | Edit |
|---|---|
| `Extensions.swift` | `PeerExtension.isOffered`; `PeerSourcing.nodePort` and `refresh`, its `port` is now a closure; more calls on `ExtensionHost`; client name |
| `TorrentClient.swift` | Makes the DHT service; default fetcher and exchange; settings and shutdown reach the DHT |
| `TorrentSession.swift` | 10 minute limit for metadata; a magnet that turns out private drops peers from the DHT and exchange; "ask for more peers" reaches the DHT |
| `SessionPeers.swift` | The `port` message carries the node's real port; DHT bit only where the DHT is used; second extension handshake once the metadata is there; at most 1,500 of 2,000 known addresses from strangers |
| `Peer.swift`, `Hashes.swift`, `ResumeFile.swift` | `KnownPeer.hints`; peer id prefix; `TorrentFiles.write` |
| `UDPPort.swift` | `rebind`, for a changed port |
| `Torrents.swift` (test support) | `waitForClose` reads in larger parts; one initialiser no longer file-private |
| `NetworkTests.swift`, `Harness.swift`, `FormatTests.swift` | The fake source follows the protocol; one test removes the fetcher; test clients have the DHT off unless asked; the client name is now "MacDM 1.0" |

## Where later packages plug in

- IPv6 DHT: `DHTFamily` holds every size and key. `DHTService` runs one node; it needs a second and
  routing by address family. `dht.dat` has separate keys and keeps the other family's data.
- BEP 42: `DHTConfiguration.makeNodeID`. A node's id is fixed, so a new id means a new `DHTNode`.
- uTP, encryption, hole punching: `KnownPeer.hints` holds the exchange flags of a peer.
- Version 2: `MetadataExchange` never looks at the hash; `TorrentSession.metadataArrived` does, with
  SHA-1 only. The DHT uses every `InfoHash.wireHashes`.
- Extension ids are positions in `TorrentSession.handlers`. An extension placed after `ut_pex` would
  change its id when a magnet turns out private: put new ones before it, or make the ids fixed.

## Test load

`DHTTests` simulates whole networks and takes about 17 s of processor time. It runs one test at a time,
because tests in other modules measure real time and failed when it used every core.

## Not verified

- No contact with the public routers, other clients, or real NATs. Host name lookup is untested; only
  address literals went through `SystemResolver`.
- Largest network tested: 120 nodes, in process.
- The app does not use the torrent client yet (WP28), so nothing was checked by running it.
