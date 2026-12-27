# WP31 report — version 2 and hybrid torrents

## Built

| File | What |
|---|---|
| `Merkle.swift` | 32-byte hashes, trees padded with zeros, hash requests and the check of their proofs |
| `Version2.swift` | `file tree` parser, comparison of the two file lists of a hybrid, piece layers, both info-hashes |
| `HashExchange.swift` | Whom to ask for which hashes (no clock, no socket); answering such requests |
| `SessionHashes.swift` | The session's part: piece layers for magnets, proof of wrong blocks, comparing both hash sets, joining the second swarm |
| `PieceVerifier.swift` | Rewritten: SHA-1, trees, or both |
| `Tools/bep52/` | Independent reference in Python (standard library only) with its own tests, run by `scripts/test.sh` |
| `MacDMTestSupport/TorrentsV2.swift` | Builder for version 2 and hybrid torrents, test trees, runner for the reference |

Files are laid out as one stream with made-up padding between them, so storage, picker and spans work as
before. Padding is never requested or written; version 1 peers that ask for it get zeros.
`v2Unsupported` is gone. Choices and deviations: `docs/questions/WP31.md`.

## Acceptance cases

| Case | State |
|---|---|
| T37 | Pass: one file and several files, own client to own client, test tracker, every root compared |
| T38 | Pass: scripted version 1-only and version 2-only peers, each in its own swarm; both announced to |
| T39 | Pass: from a torrent file and from a magnet link, with either kind of peer |
| T40 | Pass: the block is proven wrong and its sender banned after three; also without anyone who has proofs |
| T41 | Pass: 700 pieces in one file; over uTP with TCP shut off; also hybrids by either hash, and peers that refuse or lie about hashes |
| T42 | Pass: 20,000 damaged proofs; also 20,000 damaged file trees and 20,000 hash messages |

Transfer tests are in `Version2TransferTests`, the others in `Version2FormatTests`.

## Checked against what

- **Python reference:** torrent bytes, info-hashes, roots and piece layers for ten layouts in both versions
  (among them all that the brief names), and tree roots for eleven sizes around block and piece borders.
  The reference was written by the same author from the same document, so a misreading of BEP 52 could be
  in both.
- **First principles:** padding with 32 zero bytes, written out with plain SHA-256.
- **Own code only:** hash messages, proofs (the test trees are separate code in the test support), the
  reserved bit, the raise from version 1 to 2, hybrid rules beyond the byte layout.

## Edits in existing files

| File | Edit |
|---|---|
| `Metainfo.swift` | Reads and writes version 2 parts; refuses later versions |
| `Hashes.swift`, `MagnetLink.swift` | Info-hash from either or both; `urn:btmh:` |
| `PieceGeometry.swift`, `TorrentStorage.swift`, `TorrentContent.swift` | Piece size without padding; zeros for padding when uploading; piece hashes that arrive later |
| `PiecePicker.swift` | `blocksFailed`: keeps the good blocks of a wrong piece |
| `PeerMessage.swift` | Messages 21 to 23 and their size limits |
| `Peer.swift`, `SessionPeers.swift` | Swarm of a connection and an address; the new messages; wrong pieces go to `SessionHashes` |
| `TorrentSession.swift` | One announcement per info-hash; waiting for piece hashes; second info-hash; stored torrent files are parsed on the hash queue |
| `TorrentClient.swift` | Finds a torrent by any of its hashes; offers the version 2 bit |
| `Extensions.swift` | Metadata is also served while piece hashes are missing |
| `Torrents.swift` (test support) | `ScriptedSeeder` answers for the hash it is asked for, can refuse others and answer hash requests |
| `FormatTests.swift`, `CodingTests.swift` | Version 2 is accepted now; the new model fields |
| `Harness.swift`, `TransferTests.swift` | Waits give up after 2 minutes instead of 30 s; T9 no longer counts blocks still on their way to the killed leecher |
| `TransferTests.swift` | T10 waits for the pause to reach its log |
| `DiscoveryTests.swift` | `magnetGivesUpAfterTenMinutes` waits for the handshake before it moves the clock |
| Models | See `docs/contract-changes.md` |

## Left for the integrator, outside this package's files

WP28 was written for version 1 hashes only. For a job with a pure version 2 torrent, `infoHash` holds the
shortened SHA-256 hash, so:

- `JobRow.magnetLink` and `TorrentLink.plainMagnet` make a `urn:btih:` link that finds nothing. With
  `infoHashV2` set, the link needs `xt=urn:btmh:1220<infoHashV2>`; a hybrid can have both.
- `QueueController.job(withHash:)` and `AppModel.torrentJob` look only at `infoHash`, so the same hybrid
  added by its other hash is not found; the second job then fails with `jobAlreadyRunning`.
- `ClipboardRules` knows only `urn:btih:`, so a copied link with only `urn:btmh:` is not offered.

## Not verified

- No other BitTorrent client and no torrent made by other software has been tried.
- The metadata that a peer sends (at most 10 MiB) is hashed on the session's queue, as before this package:
  the answer decides at once whether the peer is struck. Everything else is hashed on the hash queue.
- The app was not started. It uses the torrent client since WP28, which was merged at the end.

## Test run

`MACDM_SKIP_UI_TESTS=1 scripts/test.sh` on the merged branch; the figures are in the hand-over message.
UI tests were not run.
