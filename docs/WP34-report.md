# WP34 report: client features and performance

Spec/13 sections 20.8 to 20.17 and 20.19. Contract changes are in `contract-changes.md`, decisions and questions
in `questions/WP34.md`.

**No real tracker, peer, proxy, router, blocklist provider or other BitTorrent client has been tried.** Everything
ran on loopback, in memory, or on files made by the tests.

## What there is now

| Section | Part | Where |
|---|---|---|
| 14 | Slow start for uTP (also added to the specification) | `LEDBAT` |
| 20.8 | Super-seeding | `SuperSeeding` |
| 20.9 | Download in order, first and last pieces first | `PieceOrder` |
| 20.10 | Limits of one torrent | `TorrentOptions` |
| 20.11 | Queue limits, slow torrents, Force Start | `TorrentQueueing` |
| 20.12 | Set Location, Rename, Locate, Download Again, Check Files, allocation, `.part`, delete to the Trash | `TorrentMover`, `ClientFiles`, `SessionFiles`, `TorrentFileCommands` |
| 20.13 | Creation: versions 1, 2 and hybrid, in the client, the queue, and `macdm-cli torrent create` | `TorrentCreator`, `TorrentCreation`, `CreateCommand` |
| 20.14 | Watch folder | `WatchFolder` |
| 20.15 | Blocklist (P2P, CIDR and plain formats, gzip), weekly refresh, bans | `Blocklist`, `PeerFilters` |
| 20.16 | Proxy for trackers, peers and web seeds | `Proxy` |
| 20.17 | Statistics | `StatisticsKeeper` |
| 20.19 | Performance | `WriteCache`, `PiecePicker`, `Metainfo` |

`checkpoint()` no longer holds up the network: the session's queue only copies its state, and the storage queue
writes.

## Acceptance

| Case | State |
|---|---|
| T56 to T59 | Pass (`OptionTests`, `TorrentLimitTests`) |
| T60 to T63 | Pass (`StorageTests`, `TorrentFileTests`) |
| T64 | Pass. Every version and piece size is byte for byte what the Python references make (`Tools/bep3`, `Tools/bep52`), and a second client downloads it |
| T65 | Pass (`WatchFolderTests`) |
| T66 | Pass. 20,000 rounds of damaged input, gzip bombs refused |
| T67 | Pass. A test fails if any socket goes to another place than the proxy, or if a datagram is sent |
| T68 | Pass (`StatisticsTests`) |
| T69 | See below |

## Performance

@@PERF@@

## For the interface

Everything a view needs. `controller` is the `QueueController`, `client` the `TorrentClient`. Errors named here have
a `message` that can be shown as it is.

### One torrent

| For | Call |
|---|---|
| Upload limit, most peers, upload slots, ignore the global limits, in order, first and last first, super-seeding | `controller.update(_ id: Job.ID, _ change: JobEdit) async` with `.torrentOptions(TorrentOptions)`; read them from `Job.torrent.options` (`uploadLimit: Int64?`, `maximumPeers: Int?`, `uploadSlots: Int?`, `ignoresGlobalLimits`, `inOrder`, `firstAndLastFirst`, `superSeeding`) |
| Download limit | `controller.update(id, .speedLimit(Int64?))`, as for other downloads |
| Force Start | `controller.forceStart(_ ids: [Job.ID], _ isForced: Bool = true) async`; state in `TorrentOptions.isForced` |
| Files and priorities, also of a completed torrent | `controller.update(id, .torrentFiles([TorrentFile]))` |
| Set Location | `controller.moveTorrent(_ id: Job.ID, to directory: String) async throws` (`TorrentFilesError`); `controller.cancelTorrentMove(_ id: Job.ID) async`; progress in `TorrentProgress.phase == .moving(Double)` |
| Rename | `controller.renameTorrent(_ id: Job.ID, to text: String) async throws`; `controller.renameTorrentFile(_ id: Job.ID, _ file: Int, to text: String) async throws`, where `file` is an index into `TorrentState.files` |
| Files have gone | `controller.locateTorrent(_ id: Job.ID, at place: URL) async throws`; `controller.downloadTorrentAgain(_ id: Job.ID) async` |
| Check Files | `controller.recheck(_ ids: [Job.ID]) async`; `controller.cancelRecheck(_ ids: [Job.ID]) async` |
| Remove and Delete Data | `controller.removeWithData(_ ids: [Job.ID]) async -> [Job.ID]`; returns those whose files could not be moved to the Trash |

### Create Torrent

| For | Call |
|---|---|
| Files, size and pieces, before creating | `controller.summarizeTorrent(_ recipe: TorrentRecipe) async throws -> TorrentRecipeSummary` |
| Create, with progress; cancelling the task stops it | `controller.createTorrent(_ recipe: TorrentRecipe, output: URL, startSeeding: Bool = true, progress: @escaping @Sendable (Double) -> Void = { _ in }) async throws -> (torrent: CreatedTorrent, job: Job.ID?)` (`TorrentCreationError`) |
| Piece sizes for the menu; trackers typed as text, an empty line between tiers | `TorrentRecipe.pieceLengths: [Int64]`; `TorrentRecipe.automaticPieceLength(_ totalBytes: Int64) -> Int64`; `TorrentRecipe.trackers(_ text: String) -> [[String]]` |

### Settings

| For | Where |
|---|---|
| Queue limits | `Settings.torrentMaxActiveDownloads`, `torrentMaxActiveSeeds`, `torrentMaxActive`, `torrentIgnoreSlow` |
| Allocation, `.part` | `Settings.torrentPreallocation` (`.sparse`, `.full`), `torrentPartSuffix` |
| Watch folder | `Settings.torrentWatchFolder` (empty: off), `torrentWatchFolderDeletes`; problems: `controller.watchFolderProblems() -> AsyncStream<WatchFolderProblem>` |
| Proxy | `Settings.torrentUseProxy`; one sentence about what it does: `Settings.torrentProxyNote: String?` |
| Blocklist | `Settings.torrentBlocklistEnabled`, `torrentBlocklistURL`; `client.blocklistStatus() async -> BlocklistStatus`; `client.importBlocklist(_ file: URL) async throws(BlocklistError)`; `client.refreshBlocklist() async throws(BlocklistError)`; `client.removeBlocklist() async` |
| Bans | `client.bannedPeers() async -> [BannedPeer]`; `client.unban(_ address: String) async` |
| Statistics | `client.torrentStatistics() async -> TorrentStatistics`; `client.resetTorrentStatistics() async` |

After a change of settings: `controller.settingsDidChange() async`, as before.

@@APP@@

## Checked by

@@TESTS@@

## Not verified

- No real tracker, peer, proxy, blocklist address, router or other BitTorrent client. Created torrents were compared with
  the Python references and downloaded by our own client only.
- Set Location between two real disks was tried with disk images only.
- Sleep and wake were simulated.
- The real-swarm check of section 20.19 needs the owner's go-ahead and was not run.
- Nothing here has a view yet, so none of it has been used by hand in the app. `macdm-cli torrent create` was.

## Known limits

- Ordinary downloads through a SOCKS proxy with a password: the download engine cannot send the password. Torrents and
  web seeds can. See `questions/WP34.md`.
- Torrents that ignore the global limits still count when the rest is shared out between torrents.
