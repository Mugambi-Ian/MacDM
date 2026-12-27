# Review of the torrent client

Scope: `Packages/MacDMCore/Sources/MacDMTorrent` as of `05fd664`, read against hostile input. Every fix
has a test in `ReviewTests.swift` that failed before it. The features of wp34 were merged at the end: the
fixes were fitted to them and all tests run again, but of the new code only the proxy was looked at.

## Confirmed and fixed

| # | Severity | Where | Trigger | Test |
|---|---|---|---|---|
| 1 | high | `RouterLink.swift`, `HTTPReply.parse` | A device in the local network answers with thousands of `HTTP/1.1 100`: recursion, stack overflow, crash | `manyInterimAnswersOfARouterAreRead` |
| 2 | high | `Metainfo.checkCollisions` | A torrent file or magnet metadata with deep paths: 0.9 MB took 10.8 s of processor time and about 175 MB, 10 MiB far more | `deepPathsAreCheapToCheck` |
| 3 | high | `SessionPeers`, `TorrentSession.tick` | Four peers take the last blocks and send only `unchoke`: the request timeout never came, the torrent never finished | `peersThatOnlyUnchokeDoNotHoldBlocks` |
| 4 | high | `PiecePicker.startPiece` | A peer has pieces nobody else has, sends a block of each and chokes: the memory for started pieces was full, nothing new was fetched while it stayed | `piecesNobodyCanFinishMakeRoom` |
| 5 | high | `TorrentSession.open`, `partName` | No stranger needed: a torrent named like a running HTTP download took its `.macdmpart` over, cut and overwrote it | `thePartialFileOfAnotherDownloadIsLeftAlone` |
| 6 | high | `TorrentSession.end` | No stranger needed: pause or quit while the files get their final names; everything was downloaded again under another name | `aPauseWhileTheFilesGetTheirNamesKeepsTheDownload` |
| 7 | medium | `SessionPeers`, upload window | Requests for one byte: up to about 524,000 reads and writes in hand for a peer that never reads | `tinyRequestsAreLimitedToo` |
| 8 | medium | `SessionPeers`, private torrents | A private version 2 magnet link waiting for its piece hashes offered the DHT, told peers the port of our node and took theirs | `aPrivateTorrentWithoutItsPieceHashesKeepsTheDHTOut` |
| 9 | low | `Metainfo.isPrivate` | `private` with another number than 1 was public here and private in other clients | `anyNumberButZeroMeansPrivate` |
| 10 | low | `SessionPeers`, `interested` | Repeated `interested` made the client choose among all peers each time | `repeatedInterestIsNoNews` |
| 11 | low | `SessionPeers.rechoke` | A peer snubbed while downloading was kept out of the regular slots for as long as we seeded | `whoWasSlowToGiveMayStillReceive` |
| 12 | low | `TorrentStorage.removePads` | A foreign file in `.macdm-pad` failed a complete download at the end, every time | `strangeFilesAmongThePaddingDoNotStopTheEnd` |
| 13 | low | `TorrentSession.end` | No stranger needed: `completed` was cancelled on its way when a torrent that does not seed ended, and then left out; the tracker did not count the download. Seen in a full run on a busy Mac | `completedStillArrivesWhenTheTorrentStops` |

## Suspected, not proven and not changed

- A crash between the final rename and saving the record: the record names the partial file, so the torrent probably starts over beside the finished files. A window of milliseconds.
- Version 1 padding files whose bytes are not zero: such a piece cannot be read back as it was hashed, so a check would not complete. Only a broken or hostile torrent has them.
- A finished file replaced by another of the same size while the app was closed is trusted until the next check.
- Trackers and web seeds named by a torrent may lie in the local network. Web seeds refuse this Mac; HTTP trackers do not, so a torrent can make the client send a GET to a port of this Mac.
- A tracker's failure text is shown. If it repeats a passkey without an address around it, the passkey is shown.
- A peer that uses the peer id of another keeps the honest one out.
- With a single upload slot there is no optimistic one, so a newcomer may wait for a long time.
- More than about 466,000 `have` at once exceed the write limit and end connections, in torrents that large.
- Metadata of a magnet link close to 10 MiB might exceed the limit once saved as a torrent file, and be unreadable after a restart.
- `HTTPReply.parse` starts over with each part received: quadratic, local network only, ended by the 5 s limit.
- Cost per message grows with the number of waiting pieces (`requestMore`, `needsAny`) in very large torrents. Not measured.
- A peer that claims to have everything turns super-seeding off for that torrent for good (`seedAppeared`), whether or not it is true.

## Read and found sound

- Bencode: bounds, depth, overflow. Peer messages: lengths, indexes, bit fields.
- Hybrid torrents from a version 1 magnet link (`docs/questions/WP31.md`): the provisional rule holds. Pieces pass SHA-1, the version 2 trees are compared before the download may finish, and a mismatch fails it.
- Hash proofs and who is blamed; a piece counts only after its hash and the write.
- Storage: spans within the files, symbolic links not followed, final rename never replaces.
- DHT: answers matched to queries, tokens, limits of store, routing table and lookups, BEP 42 vote.
- Trackers: size after decompression, transaction ids, intervals, errors without the address.
- PCP, NAT-PMP, UPnP, local discovery: lengths, same host only, own network only.
- uTP: windows, numbers around the wrap, acknowledgements of any kind; counts stay right in the new test with random input.
- Proxy (wp34): every place that opens a connection asks the gate, everything over UDP is off with SOCKS, and our IPv6 address is not told to trackers. `ProxyTests` checks this at the sockets.
- Encryption `require` never opens a plain connection. BEP 27 in exchange, hole punching, local discovery and metadata.
- `nonisolated(unsafe)`: two, `UTPStream.id` and `isClosed`, both touched on the service queue only. `@unchecked Sendable`: none.

New tests with random input, seeded and limited by count: `ParserFuzz` (router answers, trackers, scrape, local discovery, uTP acknowledgements). They found nothing.

## Checked against what

- Published values: CRC-32C, BEP 42, BEP 40, BEP 6 allowed-fast, RC4, the messages in BEP 5, layouts of PCP and NAT-PMP.
- An independent program in `Tools/`: MSE, uTP packets and transfers, BEP 52 roots and hash requests, HTTP and UDP trackers.
- **Only this code and tests written with it**: extension handshake, BEP 9, BEP 11, BEP 55, BEP 14, BEP 6 messages, IPv6 DHT (BEP 32), choking and the picker's strategy, LEDBAT's behaviour among other traffic, UPnP. DHT answers we send are only read back by our own parser. The programs in `Tools/` were written for this project, so a shared misreading of a standard would not show. Nothing was tried against another client.

## Not examined

The rest of wp34 (blocklist, moving and renaming, creating, super-seeding, statistics, watch folder); the programs in `Tools/` line by line; the HTTP engine behind web seeds; real routers; behaviour in torrents of hundreds of thousands of pieces.
