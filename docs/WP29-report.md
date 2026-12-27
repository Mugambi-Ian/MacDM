# WP29 report — protocol encryption and port forwarding

## Built

| File in `MacDMTorrent` | What |
|---|---|
| `ModularArithmetic.swift` | 768-bit numbers, Montgomery exponentiation |
| `EncryptionHandshake.swift` | RC4 (CommonCrypto), the handshake for both roles, without a network |
| `EncryptedStream.swift` | The stream after it, over any `ByteStream`; `PeerDialer`: outgoing connections by policy |
| `LocalNetwork.swift` | Default router from the routing table, private ranges, `ForwardingNetwork` |
| `PortMappingPackets.swift` | PCP and NAT-PMP packets |
| `RouterLink.swift` | UDP questions and small HTTP requests to one local device |
| `UPnP.swift` | Search, description, SOAP |
| `PortForwarder.swift` | Order, renewal, removal, status |

Edits in WP26's files: `PeerListener` tells plain from encrypted handshakes and has
`accept(_: any ByteStream)` for other transports; `SessionPeers` dials through `PeerDialer`, which sends
our handshake; `TorrentClient` runs the forwarder; `TrackerSchedule.portChanged`.

Test tools: `Tools/mse/mse.py`, a separate Python implementation of the encryption handshake, with
`test_mse.py` run by `scripts/test.sh`; `EncryptionReference`, `WireTap`, `ScriptedGateway`, and
`ScriptedUPnPRouter` in `MacDMTestSupport`.

## Acceptance cases

| Case | State |
|---|---|
| T30 to T36 | Pass. Several tests each, named with the case id, in `EncryptionTests` and `PortForwardingTests` |

## What checks what

| Verified against | What |
|---|---|
| Python's `pow` | 352 exponentiations: 251 modulo the prime of the protocol, 101 modulo other odd numbers |
| Published vectors | RC4 (RFC 6229 and a common test vector). The prime was checked to be a safe prime |
| `mse.py`, byte for byte | 120 handshakes with fixed random values: every message, both roles, both methods |
| `mse.py`, live | Whole downloads with Python on either side, RC4 and plaintext after the handshake, padding 0, 512 and random |
| Packets typed in by hand from the RFCs | PCP and NAT-PMP |
| Only code written here | UPnP search, description and SOAP; the scripted routers were written by the same author |

`mse.py` has the same author as the Swift code. A shared misreading of the protocol would not show.

## Not verified

- **No real router and no real third-party BitTorrent client has been tried.**
- `ForwardingNetwork.live` has never run: no multicast search was sent, the real default router was not
  looked up, and the macOS permission prompt and the "Not allowed" status were not seen. The routing table
  reader was tried on made-up tables and on the loopback entries of the real one.
- uTP under the encryption: the layer takes any `ByteStream`, but only TCP exists so far.

## Measured

Release build, 512 MiB, one seeder and one leecher in one process, while other builds were running:
2.6 s of processor time without encryption and 4.0 s with it, both ends together. The wall clock times
(99 and 57 MiB/s) say little because of the load. Repeat with `MACDM_TORRENT_BENCH=512`.

## For the integrator

1. `App/MacDM/Info.plist` needs the key `NSLocalNetworkUsageDescription` with the text:
   `MacDM asks your router to forward a port so other BitTorrent users can connect to you.`
2. Call `TorrentClient.networkDidChange()` when the path monitor reports a change and after wake.
3. Await `TorrentClient.shutDown()` when quitting: it removes the mapping, in 3 seconds at most.
4. Settings: `TorrentEncryption.helpText` next to the encryption setting;
   `TorrentClient.portForwardingStatus.summary` and `.lastError` next to the port setting.
5. From the first start of a torrent on, the app contacts the router. Development runs do so too unless
   `torrentPortForwarding` is off.
