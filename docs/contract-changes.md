# Changes to the frozen contracts

## WP26: torrents (spec/13), granted in its brief

All additive. Data written before still loads.

- New file `Sources/MacDMModels/Torrent.swift`: `TorrentState`, `TorrentFile`, `SeedPolicy`, `SeedingState`,
  `TorrentInput`, `TorrentPreview`, `TorrentProgress`, `TorrentDownloading`.
- `JobKind.torrent`; `Job.torrent: TorrentState?`; `JobEvent.metadata(TorrentState)`.
- Nine settings, `torrentPort` to `torrentSeedPolicy` (spec/13 section 3).
- `EngineError`: `unsafePath`, `invalidTorrent`, `v2Unsupported`, `noPeers`, `metadataTimeout`,
  `filesMissing`, `portInUse` (spec/13 section 10.5).

Mechanical edits in other modules:

- `MacDMQueue/Execution.swift`: a torrent job fails with the code `torrentNotWired` instead of
  reaching the media downloader; discarding one does not call it either; `.metadata` is ignored.
- `MacDMQueue/Commands.swift`: a torrent job gets no `MediaSelection`.
- `MacDMQueueTests/BehaviourTests.swift`: one test of the above.
- `MacDMModelsTests/CodingTests.swift`: the "every field changed" fixtures include the new fields.

## WP8 — milestone 1 wiring

| Module | Change | Why |
|---|---|---|
| MacDMModels | `PostEvent.failed` gains `actualSHA256: String? = nil` | A checksum mismatch can report the hash it found. Patterns that match the case need a second element. |
| MacDMModels | `SystemActions.moveToTrash(_:) async throws` is a new requirement | One Trash for the core and the app. Every conformer has to add it. |
| MacDMModels | `URLExtraction.maximumLength` (65,536) | Longer links are dropped whole instead of being cut. |
| MacDMStore | `FileSettingsStore.setAsideDamagedFile() async throws -> URL?` | The app can start with a damaged settings file. |
| MacDMImport | `ImportEnvironment.hyperDMVersion`, and a defaulted parameter of its initialiser | The version in the import report. |
| MacDMTestSupport | `LoopbackGuard.install(in:log:) -> Log` and `LoopbackGuard.Log`; static `violations` removed | A violation belongs to the test that caused it. Names ending in `.localhost` now count as loopback. |
| MacDMTestSupport | `Process.waitByPolling(milliseconds:)` | `RangeServer.stop()` cannot hang. |
| Package.swift | `MacDMTestSupport` is a library product | The app's unit tests use it. |
| MacDMModels | `SettingsStoring.save(_:)` is replaced by `update(_:) async throws -> Settings` | Settings have several writers. A change is applied to what is stored, in one step, and the result comes back. It throws when the stored settings cannot be read. |

## WP19: checkpoint of media jobs, granted in its brief

- `MediaDownloading.checkpoint() async`, with a default that does nothing. The queue calls it before
  sleep, beside `DownloadEngine.checkpointAll()`.

## WP29: encryption and port forwarding (spec/13 sections 3, 15, 16), granted in its brief

All additive. Data written before still loads.

- `Settings.torrentEncryption: TorrentEncryption` (`.prefer`) and `Settings.torrentPortForwarding: Bool` (`true`).
- `enum TorrentEncryption { prefer, require, off }` with `helpText`, the sentence of section 15.6.
- `TorrentProgress.PeerRow.isEncrypted`, last in its initialiser, default `false` (section 20.18 shows it).

`MacDMModelsTests/CodingTests.swift`: the "every field changed" and defaults tests include the new settings.

## WP30: uTP (spec/13 sections 3, 14), granted in its brief

- `Settings.torrentUTPEnabled: Bool` (`true`). Additive; data written before still loads.
- `MacDMModelsTests/CodingTests.swift`: the "every field changed" and defaults tests include it.

## WP17 — milestone 2 wiring

| Module | Change | Why |
|---|---|---|
| MacDMModels | `CaptureHandling.withdraw(_:) async -> Bool`, with a default that returns false | A browser takes back a download it stopped waiting for. True: dropped. |
| MacDMModels | `WaitReason.volumeUnavailable`, `.expensiveNetwork`, `canBeOverruled` | The app says exactly why a download waits. Exhaustive switches need the two cases. |
| MacDMModels | `Settings.pauseOnConstrainedNetwork` is now false by default | See `docs/WP17-report.md`. |
| MacDMModels | `Features` (`streamingVideo`, `verifiesChecksums`), `JobKind.isStream`, `JobKind.stream(url:mimeType:)`, `JobError.streamingUnavailable` | Build-time switches for what is not ready. |
| MacDMModels | `JobDraft.explicitName` is also true for a name the browser chose | The name in the link must not replace it. |
| MacDMQueue | `QueueController.withdraw(_:)`; `now:` and `calendar:` on the public initialiser, with defaults | The above; app tests with a manual clock. |
| MacDMQueue | Streams are refused, and loaded ones failed, while `streamingVideo` is off | Owner's decision. |
| MacDMFeeds | `FeedController.settingsDidChange()` | The network settings count at once. |
| MacDMStore | `SingleInstanceLock.holder(paths:)`; the lock file holds the process id | The second copy brings the right one forward. |
| MacDMCapture | `CaptureServer.listeningPort()`, `listenerFailures()`; header `X-MacDM-Browser`; body field `request`; `POST /v1/requests/<id>/withdraw`; reply field `completed`; answers 400 `streamingUnavailable`, 409 `withdrawn` | Capture decisions. The extension has to be 1.1.0. |

## WP31: version 2 and hybrid torrents (spec/13 section 17), granted in its brief

Data written before still loads.

- `TorrentState.infoHashV2: String?` and `metaVersion: TorrentMetaVersion?`, last in its initialiser, default nil.
- New `enum TorrentMetaVersion { v1, v2, hybrid }`.
- `EngineError.hybridMismatch` is new. `EngineError.v2Unsupported` is gone: nothing raises it any more.
## WP28: torrent integration

Additive unless it says otherwise.

| Module | Change | Why |
|---|---|---|
| MacDMModels | `TorrentDownloading` gains `setLimits(global:perJob:)`, `networkDidChange()`, `checkpoint()`, all with defaults that do nothing | The queue drives the client only through the protocol. `TorrentClient` has the first two; `checkpoint()` is still to be written there |
| MacDMModels | `TorrentFileStoring`, `TorrentActivity`, `TorrentLink` | Stored metainfo, numbers for a row, and what counts as a torrent link |
| MacDMModels | `JobActivity.torrent`; `QueueSummary.seeding`, `.uploadBytesPerSecond` | Seeding on a completed job, the menu bar |
| MacDMModels | `JobDraft.torrent`; `JobEdit.torrentFiles`, `.seedPolicy` | The Add sheet's choices; exhaustive switches need the two cases |
| MacDMModels | `AppPaths.torrentsDirectory`, `.incomingTorrentsDirectory` | |
| MacDMStore | `FileTorrentStore` | Implements `TorrentFileStoring`, and removes orphans |
| MacDMQueue | `QueueController.init` takes `torrents:` and `torrentFiles:`, nil by default (torrents are then refused with `torrentsUnavailable`; the code `torrentNotWired` is gone) | |
| MacDMQueue | `inspectTorrent(_ draft)`, `fetchMetadata(_ preview)`, `forgetPreview`, `setSeeding`, `recheck`, `reannounce`, `torrentSnapshot` | |
| MacDMQueue | `TorrentPostProcessor` | The post-processor's finalise stage takes only a part file. This passes a torrent's file through it and handles folders itself |
| MacDMModels | `URLExtraction.links(in:)` | Web links and magnet links. `urls(in:)` no longer returns the trackers inside a magnet link |
| MacDMModels | `Features.verifiesChecksums` is removed | `Checksum.isActive(settings)` decides |
| App | `QueueFacade` gains the torrent commands, `portForwarding()`, `keepAnyway(_:)`, `extract(_:)`, all with defaults | |
| App | `CoreStack.init` takes `torrentAccess:` (this Mac only by default) and `trackerSession:` | Only `QueueFactory.make` can ask for the internet |

## WP33: protocol completeness (spec/13 sections 20.1 to 20.3 and 20.5 to 20.7), granted in its brief

All additive: new values come last in their initialisers and have defaults. Data written before still loads.

| Module | Change | Why |
|---|---|---|
| MacDMModels | `Settings.torrentLSDEnabled: Bool` (`true`) | Local discovery can be turned off |
| MacDMModels | `TorrentState.hasEditedTrackers`, `comment`, `creator`, `creationDate`; `setTrackers(_:)`, `checkedTrackers(_:)`, `maximumTrackers`, `maximumTrackerLength` | The owner's tracker list survives a restart; what the maker of the torrent says |
| MacDMModels | `TrackerListError` | Private torrents, bad addresses, too many |
| MacDMModels | `TorrentDownloading.setTrackers(_:_:)` and `trackerAddresses(_:)`, with defaults (`.notActive`, nil) | Change and show the list of a running torrent. The full addresses are not in the snapshot, because they can hold passkeys and a snapshot may be logged |
| MacDMModels | `TorrentProgress.TrackerRow.completed`; `seeds` and `leechers` now also come from scrapes | Scrape |
| MacDMModels | `TorrentProgress.PeerRow.source` | Where a peer comes from |
| MacDMModels | `TorrentProgress.peersFromLocalDiscovery`, `pieces: PieceMap?`, `webSeeds: [WebSeedRow]` | Exact bitfield, pieces in progress, availability (at most 2,000 groups), web seeds |
| MacDMModels | `WebSeedFetching`, `WebSeedConnection`, `WebSeedReply`, `WebSeedFailure` | The torrent client does not know the engine |
| MacDMQueue | `EngineWebSeeds` | Implements them over `DownloadEngine.makeFetchSession` |
| MacDMTorrent | `TorrentEnvironment.webSeeds`, nil by default: web seeds are then not used | The integrator sets it |
| MacDMTestSupport | `TorrentFixture.with(_:)`, `.list`, `.text`; `metainfo` can be set; `TorrentTracker.scrapes()` | Torrents with other fields around the same `info` |
| Tools/bttracker | `--ipv6`, `--scrape-interval`, `--no-scrape`; scrape over HTTP and UDP; `peers6` | Tests |
| Package.swift | `MacDMTorrentTests` also depends on `MacDMEngine` and `MacDMQueue` | Web seeds are tested with the real engine. No product depends on more than before |

`MacDMModelsTests/CodingTests.swift`: the "every field changed" and defaults tests include the new fields.

## WP34: client features and performance (spec/13 sections 20.8 to 20.17 and 20.19), granted in its brief

All additive except the two marked "changed". New values have defaults, and data written before still loads.

| Module | Change | Why |
|---|---|---|
| MacDMModels | `TorrentState.infoHashV1`, `options: TorrentOptions`, `path` | Hybrid torrents known by either hash; options of one torrent; where renamed or moved files are |
| MacDMModels | `TorrentOptions`, `TorrentPreallocation`, `TorrentFilesError`; `JobEdit.torrentOptions` | Sections 20.8 to 20.12 |
| MacDMModels | `TorrentState.knownHashes`, `isKnown(as:)`, `isSameTorrent(as:)`, `plainMagnet` | Duplicates across versions |
| MacDMModels | **changed:** `TorrentLink.plainMagnet(_:)` takes the torrent, not a hash | Version 2 magnets |
| MacDMModels | `SeedingState.StopReason.damaged`, `TorrentProgress.Phase.moving(Double)` | Check Files, Set Location. Exhaustive switches need the new cases |
| MacDMModels | `TorrentDownloading`: `setOptions`, `cancelRecheck`, `moveFiles`, `renameFile`, `locateFiles`, `reopen`, `filesOnDisk`, `createTorrent`, `summarizeTorrent`, `countAdded`, with defaults | The queue drives the client through it |
| MacDMModels | `Settings.torrentMaxActiveDownloads` 5, `torrentMaxActiveSeeds` 10, `torrentMaxActive` 15, `torrentIgnoreSlow` true, `torrentPreallocation` sparse, `torrentPartSuffix` false, `torrentWatchFolder` "", `torrentWatchFolderDeletes` false, `torrentBlocklistEnabled` false, `torrentBlocklistURL` "", `torrentUseProxy` false | Sections 20.10 to 20.16 |
| MacDMModels | `TorrentRecipe`, `TorrentMetaVersion`, `TorrentRecipeSummary`, `CreatedTorrent`, `TorrentCreationError` | Create Torrent |
| MacDMModels | `BlocklistStatus`, `BlocklistError`, `BannedPeer`, `Settings.torrentProxyNote`, `TorrentStatistics` | Settings and statistics |
| MacDMModels | `ProxyAddress` (`kind`, `refuseIfUnusable`), `Settings.downloadProxyNote`, `BlocklistStatus.refusesEverybody` | A proxy setting that is no proxy no longer means "no proxy": the engine and the feeds let nothing through |
| MacDMSearch | **changed:** its own `TorrentLink` is now `SearchTorrentLink`, so that it does not clash with the one in the models | Two types of one name |
| MacDMQueue | `QueueController.init` takes `trash:`; `forceStart`, `moveTorrent`, `cancelTorrentMove`, `renameTorrent`, `renameTorrentFile`, `locateTorrent`, `downloadTorrentAgain`, `removeWithData`, `cancelRecheck`, `summarizeTorrent`, `createTorrent`, `watchFolderProblems` | Commands |
| MacDMQueue | `EngineBlocklists`, `EngineSettings.forTorrents`, `EngineEnvironment.forTorrents` | Blocklist downloads and web seeds by the rules of the proxy |
| MacDMTorrent | `TorrentClient`: `blocklistStatus`, `importBlocklist`, `refreshBlocklist`, `removeBlocklist`, `bannedPeers`, `unban`, `torrentStatistics`, `resetTorrentStatistics`; `TorrentCreator`; `TorrentEnvironment.proxyPassword`, `fetchBlocklist` | Blocklist, statistics, proxy |
| MacDMTestSupport | `TestProxy`, `Version1Reference`, `Version2Reference.runPython` | Tests |
| macdm-cli | `torrent create`; the tool now depends on `MacDMTorrent` | Creation without the app |
| Tools/bep3 | A version 1 reference in Python, run by `scripts/test.sh` | Creation is checked against it |
## Security review, follow-up

All additive.

| Module | Change | Why |
|---|---|---|
| MacDMModels | `JobOrigin.isUnattended` | A feed's job is added without the owner looking: it never overwrites a file |
| MacDMModels | `URL.isNearer(than:)`, `JobRequest.refusesNearerAddresses` (false; `init(job:)` sets it for unattended jobs) | A redirect or playlist of a feed's download may not lead to the local network or this Mac from farther away |
| MacDMFeeds | `FeedError.nearerAddress` | The same for the feed itself. Exhaustive switches need the case |
| MacDMTestSupport | `RemoteStandIn` | Plays servers on the internet, without a network |
## WP35b: the interface of the later torrent packages, archive results, list fixes

Additive unless it says otherwise.

| Module | Change | Why |
|---|---|---|
| MacDMQueue | `QueueController.setTrackers(_:_:)`, `trackerAddresses(_:)` (`TorrentTrackers.swift`) | The inspector edits the list of a torrent whether it runs or not |
| MacDMQueue | Behaviour: a tracker list that the owner changed is no longer joined with the one in the client's next report, or in metadata that arrives later | A removed tracker came back |
| MacDMModels | `Job.extraction: ExtractionResult?` (`folder`, `problem`); absent in older data | What a row says after extracting |
| MacDMQueue | `QueueController.setExtraction(_:_:)` (`Extraction.swift`) | "Extract", the other parts of a set, and dismissing the warning |
| MacDMPost | `PostProcessor.ExtractionFailure`, `extractionFailures()` | Automatic extractions that fail are notified |
| MacDMPost | `PostProcessor.unpacksRar(sevenZip:)` | Settings says when the 7-Zip it found cannot unpack RAR |
| MacDMPost | Text: without any 7-Zip the message asks to install MacDM again, not to install 7-Zip | MacDM carries its own |
| MacDMModels | `ByteCount.text(_:)`; also used by the space error, the import report and `macdm-cli` | One spelling of sizes |
| App | `QueueFacade.setTrackers`, `trackerAddresses`, `setExtraction`, with defaults | |
| App | `PathControl` is replaced by `FolderLabel`; `InspectorModel.copyInfoHash()` by `copyHash(_:)`; `Format.added(_:)` takes `now:` | |
| App | Progress is shown with the summary that counts it, instead of at once and then every 250 ms | Rows and status bar agree |
### Second pass

Additive.

| Module | Change | Why |
|---|---|---|
| MacDMModels | `TorrentActivity.availability: Double?` (nil until the pieces are known) | Column Availability |
| MacDMModels | `BlocklistStatus.refusesEverybody` (false), set by the client | Settings says so once a damaged list keeps every peer out |
| MacDMModels | `SeedPolicy` is `Hashable` | Menu of policies |
| App | `TorrentFacade`, which `QueueFacade` inherits: the client's file, creation, watch folder, blocklist, ban and statistics calls, with defaults | |
| App | `SystemActing.choose(_:)`, `chooseOutput(_:)` | Panels that tests can answer |
| App | Removing a torrent with its data goes through `removeWithData`, not the Trash directly | Files of others in its folder stay |
| App | "Choose Files…" is offered for finished torrents too | The queue takes it now |
| MacDMQueue | Behaviour: a finished torrent that Check Files calls damaged, with nothing at its place, becomes `stopped(.filesMissing)` | "Locate" instead of a repair that cannot work |

## Review of the torrent client, follow-up

All additive, with decoding defaults.

| Module | Change | Why |
|---|---|---|
| MacDMModels | `URL.isNearby` | On this Mac or the local network, by the same reading as `isNearer(than:)` |
| MacDMModels | `TorrentState.ownTrackers`, kept by `setTrackers` | Trackers and web seeds nearby that came with a torrent from elsewhere are not contacted; those the owner entered are. A refused tracker is a row of its own with the status `failed` and the reason |
| MacDMModels | `PeerCommandError` with `message` | Add Peer and Ban Peer |
| MacDMTorrent | `TorrentClient.addPeer(_:_:port:)`, `banPeer(_:port:)` | The same. An added peer has no `PeerRow.source` |
| MacDMTorrent | Behaviour: a torrent whose files are missing ends with `stopped(.filesMissing)` after Check Files too, `damaged` means that they are there. A file of another size is damaged | "Locate" for missing files, a repair for the rest |
| MacDMTorrent, MacDMQueue | Behaviour: check, rename, move and file selection wait while a torrent opens | They were dropped or refused |
| MacDMQueue | Behaviour: `options.superSeeding` in the reports of the running client is taken over either way; the client reports after each change | Queue and client agree |

## Review of the torrent client, last items

All additive, with defaults.

| Module | Change | Why |
|---|---|---|
| MacDMModels | `BannedPeer.kind`: `owner` or `badData` (default) | Bans of the owner are stored, automatic ones last until MacDM quits |
| MacDMModels | `TorrentDownloading.settleMoves(_:)`, default `[:]`; the queue calls it once in `start()` | One copy after a crash during a move, and the queue knows where |
| MacDMTorrent | Behaviour: a torrent whose files were changed during a move to another volume is checked | It would be seeded with wrong pieces |
| App | `TorrentFacade.addPeer`, `banPeer`, with defaults; `AppModel.alert: AppAlert?` replaces `alertMessage` | Peers tab; alerts with a title and advice |

## Import from other download managers and torrent apps

All additive.

| Module | Change | Why |
|---|---|---|
| MacDMModels | `JobOrigin.otherApp(name:)`; it counts as captured | Never overwrites an existing file, and the queue knows whose files a torrent has |
| MacDMModels | `AppPaths.importHomeVariable`; `TorrentState.category(named:)` | Redirected runs; the queue and the importer sort alike |
| MacDMTorrent | `Bencode`, `BencodeDecoder.decode`, `TorrentDescription`, `MagnetDescription`, `TorrentImportStore` for the package only | One decoder, and records that the client reads |
| MacDMImport | Depends on MacDMTorrent; no cycle | The same |
| MacDMQueue | Behaviour: a torrent with this origin that is found damaged is not repaired by itself, and is not moved, renamed or extracted when it was complete in place | Another app may still use the files |
| MacDMModels | `FinishedDownload.wasInPlace`, default false; `PostProcessing.run(_:partPath:wasInPlace:)`, with a default | What MacDM itself has downloaded is sorted and extracted as always |
| App | `AppModel.importSession` is a `ManagerImportSession`; `SupportServices.otherApps` | One sheet for all apps |
| MacDMModels | `JobOrigin.otherApp(name:ownsFiles:)`, default false, not written when false | Damage to files that MacDM made itself is repaired without asking |
| MacDMImport | `OtherAppEnvironment.saveList`, default "not known"; `OtherAppImporter.recover()` | A crash during an import leaves nothing behind (spec/15 section 4) |
| MacDMImport | Behaviour: a file of aria2's that was changed in the last 10 minutes is not listed as finished | aria2 may still be making it |
| App | `OtherAppImporting.recover()`, with a default; quitting waits for an import whose sheet has gone | The same, and nothing made for a stopped import outlives the app |
| MacDMModels | `JobDraft.givenSecrets`, `JobDraft.unfinishedJob(among:)`, `JobDraft.finishedJob(among:)` | A link whose file is here already is not a new download (spec/07 section 2.2) |
| MacDMQueue | `updateLink(_:newURL:secrets:)`: the cookie and sign-in a browser gave with the new link | The new link is checked with them, and they replace the saved ones |
| App | `QueueFacade.updateLink(_:newURL:secrets:)`; `AppModel.takeUp`, `LinkOffer`; the capture bridge and the Add sheet look for the file before they add | The same |
| MacDMModels | `Settings.checkForUpdates`, default off | The owner's opt-in check for a newer release (spec/05 section 16) |
| App | `UpdateChecker`, `ReleaseFetching` (inert with the system hooks off), `AppModel.updateNotice`; MacDM > Check for Updates… | The same |
| MacDMPost | `ArchiveExtraction.testShare`: the fraction reported for an extraction covers the test and the unpacking together | One bar that does not start again (spec/09 section 5.4) |
| App | `JobRow.extracting`, `AppModel.extractions`, `AppModel.stopExtracting(_:)`; the row shows the progress of "Extract" with a Stop link | The same |
| MacDMPost | `ExtractedTree.examine` returns `Findings`; `ArchiveExtraction.Outcome.kept(folder:_)`, `unfinishedSuffix`, `destination`, `discardsWhenStopped`; `PostProcessor.extract(_:into:)`, `stopExtracting(_:)` | Nothing unpacked is discarded without the owner's word; "Extract To…" (spec/09 section 5.5) |
| MacDMQueue | `extractionStarted(_:)` | A new attempt takes the old problem from the row and the warnings |
| App | `QueueFacade.extract(_:into:)`, `extractionStarted(_:)`, `stopExtracting(_:)`; `JobAction.extractTo`; `AppModel.extractionToStop`, `confirmStopExtracting()`; "Stop" asks | The same |
| MacDMModels | `PostStage.checkingArchive`, `PostEvent.size(_:)` | Checking an archive is a stage without a fraction; the unpacking says how much it writes, for a speed |
| MacDMPost | `ArchiveExtraction.run(_:key:testOnly:report:)` reports events; `testShare` removed | The bar is the unpacking's alone |
| App | `JobRow.unpacking` (`Unpacking`) replaces `extracting`; `shownSpeed`, `shownTimeLeft`, `isChecking`; `confirmStopExtracting(_:)` takes the id | Bar, speed and time left for an extraction; "Stop and Remove" did nothing, the question having forgotten its archive when it closed |
| MacDMModels | `FolderPath` (`clean`, `isInside`, `moved`, `name`, `isKept`); `TorrentFilesError.fileMissing`, `.folderKept`; `TorrentDownloading.folderRenamed(_:from:to:)` | Folders and names in the tree (spec/05 section 3.2.1) |
| MacDMQueue | `rename(_:to:)`, `relocate(_:to:)`, `createFolder(in:named:)`, `renameFolder(_:to:)`; `relocating`; `fileWork` also holds downloads that are not torrents while their folder is renamed | The same. A renamed folder takes finished files, destinations, partial files and torrents along, after stopping what was running there |
| MacDMTorrent | `TorrentClient.folderRenamed(_:from:to:)` | The record of a torrent that is not active follows its folder; nothing is checked again |
| Extension 1.2.0 | Relies on, without changing them: `POST /v1/jobs` answering `ids` and `duplicates` as job ids; `GET /v1/jobs?state=active` rows with `id`, `fraction`, `status`; `macdm://show?id=` and `macdm://show`. Keeps in the profile: option `showPageNote` (default on), `recent` (five rows: name, time, outcome, count, id), and for the session `counts` (`sent`, `unseen`). The icon is the app's (`scripts/make-icon.swift --extension`) | The popup's "Downloads" list, the count on the badge and the note on the page (spec/07 sections 4.7 to 4.11) |
| App | `QueueFacade.rename`, `relocate`, `createFolder`, `renameFolder`; `AppModel.madeFolders`, `makeFolder`, `renameFolder`, `rename`, `move(_:into:)`, `folderForNewFolder`; `Prompt.Kind.rename` (was `renameTorrent`), `.newFolder`, `.renameFolder`; `FolderTree.build(_:made:home:)`; `DraggedJob`; "Rename…" and "Move To…" are for every kind of download and moved out of the Torrent submenu | The same |
| MacDMModels | `ConnectionPolicy.maximumConnections` is 256 (was 32); `ConnectionPolicy.usualMaximum` (32) is what `.default`, imports and `adaptiveStart` are held to; `Settings.adaptiveMaximum` | A ceiling above 32 for the owner to set (spec/01 section 6) |
| MacDMEngine | `AdaptiveController` climbs by steps that double while they are proven, looks inside a step that went too far, and gives back what stops paying; `HostLimit.refuse(working:)`, `delivered(working:now:)`, `cutShort`, `excuse`, `init(remembered:)`; `HostBudget`; `JobState.minSplit` follows the speed of one connection; `SegmentMap` merges finished neighbours | The same: more connections only where they pay, a host is asked for little too much, and downloads share a host |
| MacDMQueue | `connectionPolicy(for:)` gives every adaptive job `settings.adaptiveMaximum` | The setting applies to downloads already in the list |
| Tools | `rangeserver.py` option `line` | Tests for a line that is full |
