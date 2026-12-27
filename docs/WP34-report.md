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

The benches run only when `MACDM_TORRENT_BENCH` is set; its value is the size of the transfer in MiB. Every line begins
with `BENCH` and the load average (1, 5 and 15 minutes). One process for each, so that the memory of one does not count
for the next:

```
export MACDM_TORRENT_BENCH=1024
run() { swift test -c release -Xswiftc -enable-testing --no-parallel --package-path Packages/MacDMCore --filter "$1" 2>&1 | grep -E "BENCH|✘"; }
run T69_transferAndRecheck    # creation, transfer and recheck, versions 1 and 2; needs 2 GiB of free space
run T69_twoHundredPeers
run T69_fiftyIdleTorrents     # 3 to 10 minutes: the listener takes ten peers a second
run T69_largeTorrents
run T69_savingFiftyThousandPieces
run T69_choosingPieces
MACDM_TORRENT_BENCH=1 swift test -c release -Xswiftc -enable-testing --package-path Packages/MacDMCore --filter T66_halfAMillion
```

**These figures were taken while other work kept the Mac (M1 Pro, 6 fast and 2 slow cores) at a load of 36 to 156.
The first two are not settled and have to be measured on a quiet Mac.**

**Measured again on 2026-12-27 at a load of 6 (1 GiB, release build):** transfer v1 310 MiB/s (needs 150), recheck v1
5,658 MiB/s (needs 500), transfer v2 344 MiB/s, recheck v2 5,531 MiB/s, create v1 8,111 MiB/s. Both open rows of T69 pass.

| Measure | Required | Measured | State |
|---|---|---|---|
| Transfer, version 1, 1 GiB | 150 MiB/s | 211, 39, 90 MiB/s; about 8 s of processor time for both ends | Open |
| Recheck, version 1, from the disk | 500 MiB/s | 97, 1,163 MiB/s; 0.85 s of processor time | Open |
| Verification on all fast cores, not on a network queue | yes | Hash queue of its own; as many pieces at once as fast cores | Met (test) |
| One write per piece, cache of 64 MiB, bounded read cache | yes | One `pwrite` per piece and file; 64 MiB for all torrents together; 16 MiB for reads of each torrent | Met (test) |
| 200 peers at 20 MiB/s | under 100% of one core, 200 MB | 22% with the scripted peers, 59 MiB | Met |
| 50 torrents with 20 peers each, idle | 4 wake-ups a second for each | 3.86 timers for each torrent, 0.24 processor wake-ups; 1,000 peers connected, 2.7% of one core, 102 MiB | Met |
| 100,000 files or 50,000 pieces | 2 s | 333 ms, 13 ms; both together 317 ms | Met |
| Resume data, 50,000 pieces | 10 ms, never on the network path | 0.5 ms with the files; 0.03 ms on the session's queue | Met |
| 500,000 blocklist ranges (T66) | 1 s | 57 and 106 ms | Met |

The transfer uses the same processor time each run, which points at the load and not at the client, but that is not
proven. Creation ran at 1,200 to 6,500 MiB/s from a sparse file, which measures hashing and not the disk.

Changed because of the measurements: choosing a piece among 50,000 took 9.3 ms and takes 0.27 ms; 100,000 files took
3.6 to 6.5 s and take 0.33 s.

In ordinary test runs: one write per piece, the bound of both caches, at most four timers a second for each torrent
(manual clock), and hashing and saving off the network queue. Nothing there depends on the speed of the Mac.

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
| Proxy | `Settings.torrentUseProxy`; what it means, as things are set: `Settings.torrentProxyNote: String?` for torrents and `Settings.downloadProxyNote: String?` for ordinary downloads |
| Blocklist | `Settings.torrentBlocklistEnabled`, `torrentBlocklistURL`; `client.blocklistStatus() async -> BlocklistStatus`; `client.importBlocklist(_ file: URL) async throws(BlocklistError)`; `client.refreshBlocklist() async throws(BlocklistError)`; `client.removeBlocklist() async`. While `BlocklistStatus.refusesEverybody` is true no torrent connects: show `lastError.message` prominently |
| Bans | `client.bannedPeers() async -> [BannedPeer]`; `client.unban(_ address: String) async` |
| Statistics | `client.torrentStatistics() async -> TorrentStatistics`; `client.resetTorrentStatistics() async` |

After a change of settings: `controller.settingsDidChange() async`, as before.

### In the app target

`CoreStack` supplies the proxy password, blocklist downloads, and web seeds by the rules of the proxy. `QueueFacade` and
`LiveQueue` belong to the interface package, which forwards the calls above and
shows `refusesEverybody`. Still needed there: `downloadProxyNote` beside the proxy field.

## Checked by

`MACDM_SKIP_UI_TESTS=1 scripts/test.sh` on the branch with `build/integration` merged, load average 15 to 41: exit 0,
"All tests passed". Package: 1,145 tests in 90 suites passed. App unit tests: 327, passed. UI tests skipped. The benches are
skipped there and were run by hand (see the table above).

Earlier full runs of the same day, at load averages up to 175, failed in one to five tests each, seldom the same ones.
What was found in the torrent tests:

- `isBusy` of the blocklist stayed true after an import when the read at the start had been overtaken: a defect of the
  client, fixed (`anImportIsOverWhenItReturns`).
- The rest were tests that looked too early, or moved their clock on while something slow was under way. They now wait
  for the state itself. One could wait for ever (`aPauseWhileTheFilesGetTheirNamesKeepsTheDownload`).
- `T41_magnetOverUTPAlone` never connected in one full run (hybrid) and failed in an earlier one (v2). It did not happen
  again in about ten later full runs or in 48 runs of eight copies at once, and its cause is **not known**. The test now says how
  things stand when it happens.
- `T16_requestFloodKeepsMemoryStable` judges the memory of the whole test process and now lets it settle first.

Seen one to four times at high load, in other packages, and left as they are: `C6_slowLorisIsClosedWithinFiveSeconds`,
`addingManyLinksToALongListIsQuick`, `manyZipFilesInOneFolderAreNotComparedWithEachOther`,
`updateLinkKeepsOldSecretsFromTheNewSite`, `aSignInPageIsNoChangedFile`, `checksWaitForAUsableNetwork`.

## Not verified

- No real tracker, peer, proxy, blocklist address, router or other BitTorrent client. Created torrents were compared with
  the Python references and downloaded by our own client only.
- Set Location between two real disks was tried with disk images only.
- Sleep and wake were simulated.
- The real-swarm check of section 20.19 needs the owner's go-ahead and was not run.
- Nothing here has a view yet, so none of it has been used by hand in the app. `macdm-cli torrent create` was.

## Known limits

- Ordinary downloads cannot send a password to a SOCKS proxy (not in version 1): they fail. Torrents and web seeds can.
- Each torrent may hold one piece whatever the others hold, so the write cache can exceed 64 MiB when many torrents with
  large pieces download at once.
