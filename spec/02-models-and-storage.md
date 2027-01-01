# 02 — Data Model, Persistence, Secrets

Modules: `MacDMModels`, `MacDMStore`. Milestone: M1. Builder: Opus for WP0 (freezing the public types), Sonnet for the store.

`MacDMModels` has no dependencies and contains only value types, enums, protocols, and pure functions. Every other module imports it.

---

## 1. Job

```swift
public struct Job: Codable, Sendable, Identifiable, Equatable {
    public var id: UUID
    public var kind: JobKind                    // .http, .hls, .dash
    public var name: String                     // final file name, no directory
    public var explicitName: Bool               // true: never rename from server headers
    public var sources: [Source]                // [0] is primary
    public var destinationDirectory: String     // absolute path
    public var finalPath: String?               // set when completed (after sort/rename)
    public var totalBytes: Int64?
    public var receivedBytes: Int64             // last known; live value comes from JobProgress
    public var status: JobStatus
    public var category: Category
    public var autoCategory: Bool               // true: recompute category when name changes
    public var priority: Int                    // higher runs first; default 0
    public var queueIndex: Int                  // manual order within equal priority
    public var connectionPolicy: ConnectionPolicy
    public var speedLimit: Int64?               // bytes/s, per job
    public var request: RequestContext
    public var expectedSHA256: String?          // lowercase hex, 64 chars
    public var verification: VerificationState  // .none, .pending, .passed, .failed(actual)
    public var origin: JobOrigin
    public var archiveSetID: String?            // spec/09 section 5
    public var postActions: PostActionOverride? // nil: use global settings
    public var media: MediaSelection?           // spec/08; nil for .http
    public var createdAt: Date
    public var startedAt: Date?
    public var completedAt: Date?
    public var lastError: JobError?
    public var warnings: [String]
}

public enum JobKind: String, Codable, Sendable { case http, hls, dash }

public enum JobStatus: String, Codable, Sendable {
    case queued          // eligible to run when a slot is free
    case running
    case paused          // by the owner; never auto-started
    case waiting         // blocked by schedule, network, disk, or dependency; see Job.waitReason at runtime
    case processing      // post-processing after bytes are complete
    case completed
    case failed
}

public struct Source: Codable, Sendable, Equatable {
    public var url: URL                         // original URL, user-info stripped
    public var role: SourceRole                 // .primary, .mirror
    public var state: SourceState               // .unknown, .ok, .quarantined, .dead(reason)
}

public struct RequestContext: Codable, Sendable, Equatable {
    public var referer: URL?
    public var userAgent: String?               // nil: settings default
    public var headers: [HTTPHeader]            // name, value; never Cookie or Authorization
    public var hasCookie: Bool                  // secret stored under job id
    public var hasAuthorization: Bool           // secret stored under job id
}

public enum ConnectionPolicy: Codable, Sendable, Equatable {
    case adaptive(max: Int)                     // 1...32
    case fixed(Int)                             // 1...32
}

public enum JobOrigin: Codable, Sendable, Equatable {
    case manual, clipboard, dragDrop, urlScheme, service, shortcut
    case browser(name: String)
    case hyperDM(adopted: Bool)
    case feed(id: UUID, itemGUID: String)
    case otherApp(name: String)                 // spec/15
}

public struct JobError: Codable, Sendable, Equatable {
    public var code: String                     // stable machine code, e.g. "resourceChanged"
    public var message: String                  // user-facing sentence
    public var detail: String?                  // HTTP status, errno, host; no secrets
    public var date: Date
}
```

Status transitions (anything else is a bug and must assert in debug):

```
queued  -> running | paused | waiting
waiting -> queued | paused
running -> paused | waiting | processing | failed | queued (pre-empted)
processing -> completed | failed
paused  -> queued
failed  -> queued (retry) | paused | processing ("Keep Anyway" after a checksum mismatch)
completed -> queued (re-download, after confirmation)
```

The reason a job is `waiting` (`schedule`, `network`, `disk`, `constrainedNetwork`, `archiveSet`) is runtime state held by the queue and exposed for display; it is not persisted, because it is recomputed at launch.

---

## 2. Category

```swift
public enum Category: String, Codable, Sendable, CaseIterable {
    case video, music, documents, archives, apps, images, other
}
```

Classification by lowercase file extension (after stripping a trailing `.macdmpart`):

| Category | Extensions |
|---|---|
| video | mp4 m4v mkv mov avi wmv flv webm mpg mpeg ts m2ts 3gp vob ogv |
| music | mp3 m4a aac flac wav aiff aif ogg opus wma alac mid midi |
| documents | pdf doc docx xls xlsx ppt pptx pages numbers key txt rtf md epub mobi azw3 csv odt ods odp |
| archives | zip rar 7z tar gz tgz bz2 tbz xz txz zst lz lzma cab iso r00 to r99, 001 to 999, z01 to z99 |
| apps | dmg pkg app ipa exe msi deb rpm apk appimage jar |
| images | jpg jpeg png gif webp heic heif tif tiff bmp svg raw cr2 nef arw psd ico |
| other | everything else |

Multi-part names resolve by their archive type: `x.part03.rar`, `x.7z.001`, `x.zip.001` are all archives.

Sort folder names (used when "Sort into category folders" is on): `Video`, `Music`, `Documents`, `Archives`, `Apps`, `Images`, `Other`.

---

## 3. Settings

```swift
public struct Settings: Codable, Sendable, Equatable {
    // General
    public var downloadDirectory: String              // default ~/Downloads
    public var duplicatePolicy: DuplicatePolicy       // .number (default), .overwrite, .skip, .ask
    public var sortIntoCategoryFolders: Bool          // default false
    public var compactRows: Bool                      // default false
    public var launchAtLogin: Bool                    // default false
    public var showMenuBarItem: Bool                  // default true
    public var showSpeedInMenuBar: Bool               // default false
    public var keepRunningWhenWindowCloses: Bool      // default true

    // Downloads (Turbo)
    public var defaultConnectionPolicy: ConnectionPolicy   // default .adaptive(max: 32)
    public var adaptiveStart: Int                     // default 8, 1...32
    public var adaptiveMaximum: Int                   // default 32, 1...256; ceiling of every adaptive job (spec/01 section 6)
    public var maxRunningJobs: Int                    // default 3; 0 = unlimited
    public var maxTotalConnections: Int               // default 0 = unlimited
    public var userAgent: String                      // default "MacDM/1.0 (Macintosh)"
    public var connectTimeout: Int                    // seconds, default 15
    public var readIdleTimeout: Int                   // seconds, default 30
    public var stallTimeout: Int                      // seconds, default 120
    public var proxy: String                          // "" = system; http://, https://, socks5://
    public var proxyBypass: [String]

    // Speed and schedule
    public var globalLimit: Int64                     // bytes/s, 0 = none
    public var defaultJobLimit: Int64                 // bytes/s, 0 = none
    public var limitEnabled: Bool                     // the toolbar "tortoise" toggle
    public var scheduleWindows: [ScheduleWindow]      // spec/04 section 3
    public var bandwidthWindows: [BandwidthWindow]    // spec/04 section 4
    public var preventSleepWhileDownloading: Bool     // default true
    public var pauseOnConstrainedNetwork: Bool        // Low Data Mode; default true
    public var pauseOnExpensiveNetwork: Bool          // hotspot/cellular; default false

    // Capture
    public var clipboardWatch: Bool                   // default true
    public var clipboardAutoAdd: Bool                 // default false
    public var captureExtensions: [String]            // default: union of video, music, archives, apps, plus pdf, iso
    public var captureMinimumSize: Int64              // default 5 MiB; 0 = any
    public var captureAPIEnabled: Bool                // default true
    public var captureAPIPort: Int                    // default 47611
    public var captureAllowedSites: [String]          // if non-empty, only these hosts
    public var captureBlockedSites: [String]

    // Notifications
    public var notifyOnComplete: Bool                 // default true
    public var notifyOnFailure: Bool                  // default true
    public var notifyWhenAllDone: Bool                // default true
    public var playSound: Bool                        // default false

    // Post-processing (spec/09)
    public var verifyChecksums: Bool                  // default true (only when a hash is supplied)
    public var autoExtract: Bool                      // default false
    public var afterExtract: AfterExtract             // .keep (default), .trash
    public var afterEachDownload: AfterEach           // .none (default), .open, .reveal
    public var afterAllDownloads: AfterAll            // .none (default), .sleep, .shutDown, .quit
    public var postCommand: PostCommand               // text + enabled flag; default disabled
    public var webhook: Webhook                       // url + enabled flag; default disabled

    // Media (spec/08)
    public var ffmpegPath: String                     // "" = auto-discover
    public var preferredVideoHeight: Int              // 0 = highest
    public var mediaContainer: MediaContainer         // .mp4 (default), .mkv

    // Feeds (spec/10)
    public var feeds: [Feed]

    public var schemaVersion: Int                     // 1
}
```

Unknown keys in `settings.json` are preserved on rewrite (decode into a side dictionary) so a newer build's settings survive an older build.

---

## 4. Files on disk

Directory: `~/Library/Application Support/MacDM/` (created with mode 0700).

| File | Contents | Write policy |
|---|---|---|
| `settings.json` | `Settings` | On change, debounced 500 ms. |
| `jobs.json` | `{ "schemaVersion": 1, "jobs": [Job] }` | On any job change, debounced 1 s; immediately on quit. |
| `resume/<jobID>.json` | `ResumeState` (spec/01 section 9.2) | By the engine every 2 s while running; deleted when the job completes or is removed. |
| `media/<jobID>/` | HLS/DASH working state (spec/08) | By the media module. |
| `host-profiles.json` | Adaptive controller memory | When a job finishes. |
| `secrets.json` | Only when the file secret store is active (section 6) | On change; mode 0600. |
| `import/hyperdm-report.json` | Last import report (spec/03) | Once per import. |
| `import/hyperdm-unmapped.json` | HyperDM values MacDM could not map | Once per import. |
| `capture-token` | Loopback API bearer token, 43 chars base64url | Created once; mode 0600. |
| `lock` | Single-instance advisory lock (`flock`) | Held while running. |

### 4.1 Atomic write

`AtomicFile.write(data, to: url)`:

1. Write to `<name>.tmp-<pid>-<counter>` in the same directory.
2. `fsync` the file.
3. `rename` over the target.
4. `fsync` the directory.

For `jobs.json` and `settings.json` both flushes are `F_FULLFSYNC`, which also empties the drive's own cache, so that a power cut cannot bring back an older list. Every other file uses `fsync`; so do the resume sidecars, which are written every 2 s: losing the last one costs 2 s of data, and the part file's barrier (spec/01 section 9.1) keeps an older one true. Where a file system has no `F_FULLFSYNC`, `fsync` is used.

### 4.2 Reading and recovery

1. On launch, read `jobs.json`. If it fails to decode, try `jobs.json.bak` (a copy made after each successful launch read). If both fail, move the broken file to `jobs.corrupt-<timestamp>.json`, start with an empty list, and show one alert naming the file.
2. Jobs whose status was `running` or `processing` at last save become `queued` at launch. Jobs that were `waiting` become `queued`.
3. Orphan sidecars in `resume/` with no matching job are kept for 30 days, then deleted.
4. Schema migration: a `schemaVersion` lower than current runs the registered migrations in order; a higher one opens read-only with an alert ("This data was written by a newer MacDM").
5. When the last save on quit fails (a full disk), the previous `jobs.json` and `jobs.json.bak` stay as they are, and an alert offers "Try Again" and "Quit Anyway".

### 4.3 JSON conventions

- Encoder: sorted keys, ISO 8601 dates with fractional seconds, no pretty printing for `jobs.json`, pretty printing for `settings.json`.
- Enums encode as strings. Enums with payloads use `{ "type": "...", ... }`.
- Decoding is lenient to missing keys (defaults applied) and strict on type errors.

### 4.4 Single instance

On launch, take an exclusive non-blocking `flock` on `lock`. If it is held, activate the running instance (via `NSRunningApplication`), forward any launch URLs to it through the `macdm://` scheme, and exit.

---

## 5. Store API

```swift
public protocol JobStoring: Sendable {
    func loadAll() async throws -> [Job]
    func upsert(_ job: Job) async
    func remove(_ id: Job.ID) async
    func flush() async throws
}

public protocol ResumeStoring: Sendable {
    func load(_ id: Job.ID) throws -> ResumeState?
    func save(_ state: ResumeState) throws       // atomic, synchronous: called by the engine after fsync
    func delete(_ id: Job.ID)
}

public protocol SettingsStoring: Sendable {
    func load() async throws -> Settings
    func save(_ settings: Settings) async
}
```

`FileJobStore` is an actor holding the full job array in memory; `upsert` and `remove` mutate it and schedule a debounced write. With 5,000 jobs the file is about 5 MB and a write takes under 30 ms; this is acceptable and avoids a database dependency.

History size: completed jobs are kept indefinitely unless the owner sets "Remove completed after N days" (General settings, default off).

---

## 6. Secrets

Secrets are: a job's `Cookie` header value, a job's `Authorization` header value or Basic credentials, the proxy password, the webhook URL if it contains a token (the whole URL is treated as secret), archive passwords the owner chooses to remember, and the capture token.

```swift
public protocol SecretStoring: Sendable {
    func get(_ key: SecretKey) throws -> String?
    func set(_ value: String?, for key: SecretKey) throws   // nil deletes
    func removeAll(forJob id: Job.ID) throws
}

public enum SecretKey: Hashable, Sendable {
    case jobCookie(UUID), jobAuthorization(UUID), jobPassword(UUID)
    case proxyPassword, webhookURL, archivePassword(setID: String)
}
```

Two implementations:

1. `KeychainSecretStore` — generic password items in the login keychain, service `local.macdm.app`, account = key string. Used when the app is signed with a stable identity (spec/12 section 3), because an ad-hoc signature changes on every build and the keychain would prompt on every launch.
2. `FileSecretStore` — `secrets.json`, mode 0600, in Application Support. Used when the build is ad-hoc signed. This is no weaker than HyperDM, which keeps cookies in plain `state.json`.

The app picks at launch by inspecting its own code signature (`SecCodeCopySigningInformation`: ad-hoc flag). Switching from file to keychain migrates entries once and deletes `secrets.json`.

When a job is removed, its secrets are removed.

---

## 7. Formatting helpers (pure functions in `MacDMModels`)

| Function | Behaviour |
|---|---|
| `Category.classify(fileName:)` | Section 2. |
| `FileName.sanitise(_:)` | spec/01 section 2 step 5. |
| `FileName.deduplicated(_:in:)` | `name.ext` -> `name (1).ext`, `name (2).ext`, ...; for multi-part names keeps the multi-part suffix intact: `x.part01.rar` -> `x (1).part01.rar`. |
| `URLExtraction.urls(in:)` | Finds `http`/`https` URLs in free text using `NSDataDetector`, one per line or embedded; strips trailing punctuation; removes duplicates preserving order. |
| `ArchiveSet.identify(fileName:)` | spec/09 section 5.1. |

---

## 8. Acceptance tests

| # | Case | Expectation |
|---|---|---|
| S1 | Round-trip every model type through JSON | Equal after decode. |
| S2 | Decode `jobs.json` with unknown extra keys and missing optional keys | Succeeds with defaults. |
| S3 | Kill the process during 1,000 rapid `upsert` calls (child process) | `jobs.json` always decodes; never truncated. |
| S4 | Corrupt `jobs.json`, valid `.bak` | Loads from `.bak`. |
| S5 | Both corrupt | Empty list, corrupt file preserved under a new name. |
| S6 | Status transition table | Every allowed transition succeeds; every disallowed one traps in debug and is ignored with a log in release. |
| S7 | `Category.classify` | Table-driven: at least 60 names including multi-part and upper-case extensions. |
| S8 | `FileName.sanitise` and `deduplicated` | Table-driven, including 300-byte names, emoji, leading dots, `x.part01.rar`. |
| S9 | Secrets | Set, get, delete; removing a job removes its secrets; nothing secret appears in `jobs.json`. |
| S10 | 5,000 jobs | Load under 150 ms; write under 50 ms. |
| S11 | Second instance | Exits and activates the first. |
