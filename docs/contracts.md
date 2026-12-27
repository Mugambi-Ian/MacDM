# Public contracts

Every public type and protocol in `Packages/MacDMCore`, by owning module. Signatures live in the
sources; this is only an index. `MacDMModels` is frozen: changes go through the integrating agent
and are noted in `docs/contract-changes.md`.

## Things to know before writing code

- **`Category` is ambiguous** next to Foundation (the Objective-C runtime has one too). Each target
  has an `Aliases.swift` that makes the plain name mean ours; copy that file into any new target.
  In the app, `Settings` also means ours: write `SwiftUI.Settings` for the scene.
- **Paths** come from `AppPaths.current()`; default settings for a first launch from
  `Settings(paths:)`. Never build an Application Support path by hand.
- **JSON** goes through `MacDMJSON.encoder(pretty:)` and `.decoder()`. Dates keep milliseconds; use
  `Date.now.roundedToMilliseconds` for stored dates.
- **Status changes** go through `Job.transition(to:)`, which traps in debug builds on a forbidden
  move. Staying in the same status counts as forbidden. `recoverAfterLaunch()` is the one exception.
- **Queue tests** script the engine through `Downloading`; `QueueController` takes any conformer.
- **A pause the engine decided on itself** (disk full, volume gone) is sent as
  `.warning(.pausing(reason))` and then `.paused(state)`.
- **The sidecar outlives `.finished`.** The engine saves it one last time, for unranged downloads as
  well; post-processing reads the final URL and `Last-Modified` from it, then deletes it.
- **AppKit stays in the app.** The core reaches it through `SystemActions`, `OwnerPrompting`,
  `SystemConditions.systemEvents()`, and `ImportEnvironment.isHyperDMRunning`.
- **Secrets** travel as `JobSecrets`, which never prints its values. The webhook address and proxy
  password are in the secret store only; `Settings.webhook` just says whether there is one.
- **Warnings are errors** in every target.
- **The Trash** is `SystemActions.moveToTrash(_:)`; the post-processor and the app's Remove use the same one.
- **`QueueFactory`** in the app decides between `SampleQueue` (tests, `-MacDMSampleData`) and `LiveQueue`.
  Everything on the live side is built once, in `CoreStack`.
- `MacDMTestSupport` (for test targets) has `RangeServer`, `RangeContent`, `ManualClock`,
  `LoopbackGuard`, `TemporaryDirectory`, and in-memory versions of every store.

## MacDMModels — implemented (WP0)

| File | Kind | Name |
|---|---|---|
| AppPaths.swift | struct | `AppPaths` |
| ArchiveSet.swift | enum | `ArchiveSet` |
| Category.swift | enum | `Category` |
| Drafts.swift | struct | `JobDraft` |
| Drafts.swift | enum | `AddOutcome` |
| Drafts.swift | enum | `JobEdit` |
| Drafts.swift | enum | `PartFileDisposition` |
| Engine.swift | struct | `JobRequest` |
| Engine.swift | struct | `EngineSettings` |
| Engine.swift | struct | `Segment` |
| Engine.swift | enum | `SegmentError` |
| Engine.swift | struct | `ResumeState` |
| Engine.swift | struct | `SourceResume` |
| Engine.swift | enum | `AdoptionOrigin` |
| Engine.swift | struct | `HostProfile` |
| Engine.swift | enum | `JobEvent` |
| Engine.swift | struct | `ProbeResult` |
| Engine.swift | struct | `FinishedDownload` |
| Engine.swift | struct | `JobProgress` |
| Engine.swift | enum | `SegmentState` |
| Engine.swift | struct | `SegmentSnapshot` |
| Engine.swift | struct | `SourceStatus` |
| Engine.swift | enum | `PauseReason` |
| Engine.swift | enum | `EngineWarning` |
| Engine.swift | enum | `EngineError` |
| Feed.swift | struct | `Feed` |
| Feed.swift | struct | `FeedItem` |
| Feed.swift | struct | `Enclosure` |
| Feed.swift | enum | `ItemState` |
| FileName.swift | enum | `FileName` |
| JSONCoding.swift | enum | `MacDMJSON` |
| JSONCoding.swift | enum | `JSONValue` |
| Job.swift | struct | `Job` |
| Job.swift | enum | `JobKind` |
| Job.swift | enum | `JobStatus` |
| Job.swift | enum | `WaitReason` |
| Job.swift | struct | `Source` |
| Job.swift | enum | `SourceRole` |
| Job.swift | enum | `SourceState` |
| Job.swift | struct | `HTTPHeader` |
| Job.swift | struct | `RequestContext` |
| Job.swift | struct | `JobSecrets` |
| Job.swift | enum | `ConnectionPolicy` |
| Job.swift | enum | `JobOrigin` |
| Job.swift | enum | `VerificationState` |
| Job.swift | struct | `JobError` |
| Job.swift | struct | `JobsDocument` |
| Media.swift | struct | `MediaManifest` |
| Media.swift | struct | `VideoOption` |
| Media.swift | struct | `AudioOption` |
| Media.swift | struct | `SubtitleOption` |
| Media.swift | enum | `Protection` |
| Media.swift | enum | `MediaContainer` |
| Media.swift | struct | `MediaSelection` |
| Media.swift | struct | `MediaResumeState` |
| Media.swift | enum | `MediaTrackKind` |
| Media.swift | struct | `MediaTrackState` |
| Media.swift | struct | `MediaPieceState` |
| Post.swift | enum | `PostEvent` |
| Post.swift | enum | `PostStage` |
| Post.swift | enum | `DuplicatePolicy` |
| Post.swift | enum | `AfterExtract` |
| Post.swift | enum | `AfterEach` |
| Post.swift | enum | `AfterAll` |
| Post.swift | struct | `PostCommand` |
| Post.swift | struct | `Webhook` |
| Post.swift | struct | `PostActionOverride` |
| Post.swift | protocol | `SystemActions` |
| Post.swift | enum | `DuplicateChoice` |
| Post.swift | struct | `ArchivePasswordReply` |
| Post.swift | protocol | `OwnerPrompting` |
| Post.swift | enum | `ExternalTool` |
| Post.swift | struct | `ToolLocation` |
| Post.swift | protocol | `ToolLocating` |
| Protocols.swift | protocol | `JobStoring` |
| Protocols.swift | protocol | `ResumeStoring` |
| Protocols.swift | protocol | `SettingsStoring` |
| Protocols.swift | protocol | `HostProfileStoring` |
| Protocols.swift | protocol | `Downloading` |
| Protocols.swift | protocol | `MediaDownloading` |
| Protocols.swift | protocol | `PostProcessing` |
| Protocols.swift | protocol | `DraftAccepting` |
| Protocols.swift | protocol | `JobInserting` |
| Protocols.swift | struct | `CaptureStatus` |
| Protocols.swift | struct | `CaptureJob` |
| Protocols.swift | protocol | `CaptureHandling` |
| Queue.swift | enum | `QueueEvent` |
| Queue.swift | struct | `JobActivity` |
| Queue.swift | struct | `QueueSummary` |
| Queue.swift | struct | `ScheduleChange` |
| Queue.swift | enum | `Weekday` |
| Queue.swift | struct | `TimeOfDay` |
| Queue.swift | struct | `ScheduleWindow` |
| Queue.swift | struct | `BandwidthWindow` |
| Queue.swift | struct | `NetworkState` |
| Queue.swift | enum | `SystemEvent` |
| Queue.swift | protocol | `SystemConditions` |
| Queue.swift | struct | `UnrestrictedConditions` |
| Secrets.swift | enum | `SecretKey` |
| Secrets.swift | protocol | `SecretStoring` |
| Settings.swift | struct | `Settings` |
| URLTools.swift | enum | `URLExtraction` |
| Features.swift | enum | `Features` |
| Search.swift | struct | `SearchSource` |
| Torrent.swift | struct | `TorrentState` |
| Torrent.swift | struct | `TorrentFile` |
| Torrent.swift | enum | `SeedPolicy` |
| Torrent.swift | enum | `SeedingState` |
| Torrent.swift | enum | `TorrentInput` |
| Torrent.swift | struct | `TorrentPreview` |
| Torrent.swift | struct | `TorrentProgress` |
| Torrent.swift | enum | `TorrentEncryption` |
| Torrent.swift | protocol | `TorrentDownloading` (implemented by `TorrentClient`) |
| Torrent.swift | protocol | `TorrentFileStoring` (implemented by `FileTorrentStore`) |
| Torrent.swift | struct | `TorrentActivity` |
| TorrentDetails.swift | structs | `TorrentProgress.PieceMap`, `TorrentProgress.WebSeedRow` |
| TorrentDetails.swift | enum | `TrackerListError` |
| TorrentDetails.swift | protocols | `WebSeedFetching`, `WebSeedConnection` (implemented by `EngineWebSeeds`) |
| TorrentDetails.swift | struct, enum | `WebSeedReply`, `WebSeedFailure` |
| Torrent.swift | enum | `TorrentLink` (which links and files are torrents; `MacDMSearch` has a struct of the same name: qualify it where both are imported) |

## MacDMStore — WP2; `ToolLocator` built by the integrator

| File | Kind | Name |
|---|---|---|
| Store.swift | enum | `AtomicFile` |
| Store.swift | enum | `StoreNotice` |
| Store.swift | actor | `FileJobStore` (implements `JobStoring`) |
| Store.swift | class | `FileResumeStore` (implements `ResumeStoring`) |
| Store.swift | actor | `FileSettingsStore` (implements `SettingsStoring`) |
| Store.swift | actor | `FileHostProfileStore` (implements `HostProfileStoring`) |
| Store.swift | class | `KeychainSecretStore` (implements `SecretStoring`) |
| Store.swift | class | `FileSecretStore` (implements `SecretStoring`) |
| Store.swift | enum | `SecretStores` |
| Store.swift | class | `SingleInstanceLock` |
| Store.swift | actor | `ToolLocator` (implements `ToolLocating`) |
| FileTorrentStore.swift | class | `FileTorrentStore` (implements `TorrentFileStoring`) |

## MacDMEngine — WP1

| File | Kind | Name |
|---|---|---|
| DownloadEngine.swift | actor | `DownloadEngine` (implements `Downloading`) |
| DownloadEngine.swift | struct | `EngineEnvironment` |
| DownloadEngine.swift | struct | `SessionFactory` |

## MacDMMedia — WP18, WP19

| File | Kind | Name |
|---|---|---|
| MediaDownloader.swift | actor | `MediaDownloader` (implements `MediaDownloading`) |
| MediaDownloader.swift | struct | `MediaEnvironment` |
| MediaDownloader.swift | enum | `MediaDefaults` |

## MacDMPost — WP5; `Checksum` WP21, `extract` WP22, commands and `AfterAllController` WP23

| File | Kind | Name |
|---|---|---|
| PostProcessor.swift | actor | `PostProcessor` (implements `PostProcessing`) |
| PostProcessor.swift | struct | `PostEnvironment` |
| PostProcessor.swift | enum | `Checksum` |
| PostProcessor.swift | actor | `AfterAllController` |
| PostActions.swift | struct | `PostActions` |
| WebhookSender.swift | enum | `WebhookAddress` |

## MacDMFeeds — WP24

| File | Kind | Name |
|---|---|---|
| FeedController.swift | actor | `FeedController` |
| FeedController.swift | struct | `FeedEnvironment` |
| FeedController.swift | enum | `FeedEvent` |
| FeedController.swift | struct | `ParsedFeed` |
| FeedController.swift | enum | `FeedError` |
| FeedController.swift | enum | `FeedParser` |
| FeedRules.swift | struct | `FeedFilter` |
| SafeXML.swift | enum | `SafeXML` |
| Syndication.swift | struct | `SyndicationFeed` |

## MacDMImport — WP3

| File | Kind | Name |
|---|---|---|
| HyperDMImporter.swift | actor | `HyperDMImporter` |
| HyperDMImporter.swift | struct | `ImportEnvironment` |
| HyperDMImporter.swift | struct | `ImportPlan` |
| HyperDMImporter.swift | struct | `PlannedJob` |
| HyperDMImporter.swift | enum | `PlannedAction` |
| HyperDMImporter.swift | struct | `AdoptionCandidate` |
| HyperDMImporter.swift | struct | `ImportOptions` |
| HyperDMImporter.swift | enum | `ImportEvent` |
| HyperDMImporter.swift | enum | `ImportError` |
| HyperDMImporter.swift | struct | `ImportReport` |
| HyperDMMeta.swift | struct | `HyperDMMeta` |
| HyperDMMeta.swift | enum | `HyperDMMetaError` |

## MacDMEngine — package-level fetch seam (WP18; reused by media and, later, torrent web seeds)

| File | Kind | Symbol |
|---|---|---|
| DownloadEngine.swift | method (`package`) | `DownloadEngine.makeFetchSession(_:)` |
| MediaFetching.swift | type (`package`) | `FetchSession` (`makeConnection`, `refreshSpeedLimit`, `takeLimiterWait`, `backOff(attempt:)`, `freeSpace`, `elapsed`, `sleep`) |
| MediaFetching.swift | type (`package`) | `FetchConnection` (`data(_:range:limit:)`, `write(_:range:ifRange:limit:to:at:onBytes:)`, `close`) |
| MediaFetching.swift | types (`package`) | `FetchReply`, `FetchFailure` (`Verdict`, `verdict`, `engineError(for:)`), `FetchPace` |

## MacDMCapture — WP12; `ClipboardRules` WP11

| File | Kind | Name |
|---|---|---|
| CaptureServer.swift | actor | `CaptureServer` |
| CaptureServer.swift | enum | `CaptureServerError` |
| CaptureRules.swift | enum | `CaptureRules` (`matches(fileName:extensions:)`, the shared capture rule incl. numbered archive volumes; `isListed(host:in:)`, site lists covering subdomains) |
| ClipboardRules.swift | struct | `ClipboardOffer` |
| ClipboardRules.swift | struct | `ClipboardRules` |

## MacDMQueue — WP4; `LiveSystemConditions` WP9, `keepAnyway` WP21; torrents WP28

| File | Kind | Name |
|---|---|---|
| QueueController.swift | actor | `QueueController` (implements `DraftAccepting`, `JobInserting`). Torrents: `inspectTorrent`, `fetchMetadata`, `forgetPreview`, `setSeeding`, `recheck`, `reannounce`, `torrentSnapshot` |
| QueueController.swift | class | `LiveSystemConditions` |
| EngineWebSeeds.swift | struct | `EngineWebSeeds` (implements `WebSeedFetching`; needs a `DownloadEngine` of its own) |
| TorrentPostProcessor.swift | struct | `TorrentPostProcessor` (implements `PostProcessing` around another one) |
| TorrentFileCommands.swift, TorrentQueueing.swift, TorrentCreation.swift | extension | `QueueController`: move, rename, locate, download again, delete with data, `forceStart`, `summarizeTorrent`, `createTorrent` (WP34) |
| WatchFolder.swift | struct | `WatchFolderProblem`; `QueueController.watchFolderProblems()` (WP34) |
| EngineWebSeeds.swift | struct | `EngineBlocklists`; `EngineEnvironment.forTorrents(_:)` (WP34) |

## MacDMTorrent — WP26, WP27, WP29

| File | Kind | Name |
|---|---|---|
| PortForwarder.swift | struct | `PortForwardingStatus` |
| TokenBucket.swift | protocol | `TransferLimiting` |
| TorrentClient.swift | struct | `TorrentEnvironment` |
| TorrentClient.swift | class | `TorrentClient` (implements `TorrentDownloading`) |
| TorrentCreator.swift | enum | `TorrentCreator` (WP34) |
| Transport.swift | struct | `NetworkPolicy` (`.live` is named only in the app's `TorrentAccess`) |

## MacDMSearch — WP32

| File | Kind | Name |
|---|---|---|
| ResultParser.swift | struct | `SourceCapabilities` |
| SearchClient.swift | struct | `SearchReport` |
| SearchClient.swift | enum | `TorrentPayload` |
| SearchClient.swift | actor | `SearchClient` |
| SearchError.swift | enum | `SearchError` |
| SearchError.swift | struct | `SourceRef` |
| SearchError.swift | struct | `SourceFailure` |
| SearchResult.swift | struct | `TorrentLink` (not the enum of `MacDMModels`) |
| SearchResult.swift | struct | `SearchResult` |
| SearchResult.swift | enum | `SearchResults` |
| SourceAddress.swift | enum | `SourceAddress` |
| SourceFetcher.swift | struct | `SearchNetwork` |
| SourceList.swift | struct | `SourceList` |

## MacDMTestSupport — implemented (WP0), tests only

| File | Kind | Name |
|---|---|---|
| RangeServer.swift | class | `RangeServer` |
| RangeServer.swift | struct | `RangeContent` |
| Support.swift | class | `TemporaryDirectory` |
| Support.swift | class | `ManualClock` |
| Support.swift | class | `LoopbackGuard` |
| Support.swift | actor | `MemoryJobStore` (implements `JobStoring`) |
| Support.swift | class | `MemoryResumeStore` (implements `ResumeStoring`) |
| Support.swift | actor | `MemorySettingsStore` (implements `SettingsStoring`) |
| Support.swift | actor | `MemoryHostProfileStore` (implements `HostProfileStoring`) |
| Support.swift | class | `MemorySecretStore` (implements `SecretStoring`) |
| Encryption.swift | class | `EncryptionReference` |
| Encryption.swift | class | `WireTap` |
| Routers.swift | class | `ScriptedGateway` |
| Routers.swift | class | `ScriptedUPnPRouter` |
| ScriptedSource.swift | class | `ScriptedSource` |
| TorrentDiscovery.swift | class | `ScriptedNode` |
| TorrentDiscovery.swift | class | `ScriptedMetadataPeer` |
| Torrents.swift | class | `TorrentTracker` |
| Torrents.swift | struct | `TorrentFixture` |
| Torrents.swift | class | `ScriptedPeer` |
| Torrents.swift | class | `ScriptedSeeder` |
