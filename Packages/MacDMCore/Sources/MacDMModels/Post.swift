import Foundation

// Post-processing (spec/09).

public enum PostEvent: Sendable, Equatable {
    case stage(PostStage)
    /// 0...1 within the current stage.
    case fraction(Double)
    /// How many bytes the current stage writes in all, when that is known: with the fraction it
    /// gives a speed.
    case size(Int64)
    case warning(String)
    /// Last event on success: the job with its final path, dates, and verification filled in.
    /// `status` is left for the queue to change.
    case done(Job)
    /// Last event on failure. `actualSHA256` is what the bytes really hash to, when a checksum did
    /// not match; the queue keeps it as `VerificationState.failed(actual:)`.
    case failed(JobError, actualSHA256: String? = nil)
}

/// What a job is doing while `processing`.
public enum PostStage: String, Sendable, CaseIterable {
    /// Media jobs, before the pipeline proper: ffmpeg is combining the pieces.
    case merging
    case verifying, finalising, sorting, extracting, actions, afterAll
    /// An archive is read through before anything is unpacked. It has no fraction: unpacking is
    /// the work that the owner waits for, and its bar is its own.
    case checkingArchive

    /// Secondary line in the table.
    public var label: String {
        switch self {
        case .merging: "Merging…"
        case .verifying: "Verifying…"
        case .finalising: "Finishing…"
        case .sorting: "Sorting…"
        case .extracting: "Extracting…"
        case .checkingArchive: "Checking the archive…"
        case .actions: "Running actions…"
        case .afterAll: "Finishing up…"
        }
    }
}

public enum DuplicatePolicy: String, Codable, Sendable, CaseIterable { case number, overwrite, skip, ask }
public enum AfterExtract: String, Codable, Sendable, CaseIterable { case keep, trash }
public enum AfterEach: String, Codable, Sendable, CaseIterable { case none, open, reveal }
public enum AfterAll: String, Codable, Sendable, CaseIterable { case none, sleep, shutDown, quit }

/// Shell command run after each download. The text is never built from job values.
public struct PostCommand: Codable, Sendable, Equatable {
    public var text: String
    public var enabled: Bool
    /// "Also run when a download fails".
    public var runOnFailure: Bool

    public init(text: String = "", enabled: Bool = false, runOnFailure: Bool = false) {
        self.text = text
        self.enabled = enabled
        self.runOnFailure = runOnFailure
    }

    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        text = try c.value(.text, or: "")
        enabled = try c.value(.enabled, or: false)
        runOnFailure = try c.value(.runOnFailure, or: false)
    }
}

/// The address itself is a secret (`SecretKey.webhookURL`) and is never in settings.
public struct Webhook: Codable, Sendable, Equatable {
    public var enabled: Bool
    public var hasURL: Bool

    public init(enabled: Bool = false, hasURL: Bool = false) {
        self.enabled = enabled
        self.hasURL = hasURL
    }

    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        enabled = try c.value(.enabled, or: false)
        hasURL = try c.value(.hasURL, or: false)
    }
}

/// Per-job choices. nil members follow the global settings.
public struct PostActionOverride: Codable, Sendable, Equatable {
    public var autoExtract: Bool?
    public var afterEach: AfterEach?
    public var runCommand: Bool?
    public var sendWebhook: Bool?

    public init(autoExtract: Bool? = nil, afterEach: AfterEach? = nil, runCommand: Bool? = nil, sendWebhook: Bool? = nil) {
        self.autoExtract = autoExtract
        self.afterEach = afterEach
        self.runCommand = runCommand
        self.sendWebhook = sendWebhook
    }
}

/// Things only the app can do, because the core does not import AppKit.
public protocol SystemActions: Sendable {
    /// `NSWorkspace.open`. The caller has already excluded executables, apps, scripts, and disk images.
    func open(_ file: URL) async
    func reveal(_ files: [URL]) async
    /// Moves one item to the Trash. Throws when it is still where it was.
    func moveToTrash(_ item: URL) async throws
    /// Tells Finder and the Dock that a download finished.
    func downloadFinished(_ file: URL) async
    func sleep() async throws
    func shutDown() async throws
    func quit() async
}

public enum DuplicateChoice: String, Sendable { case replace, keepBoth, skip }

public struct ArchivePasswordReply: Sendable, Equatable {
    public var password: String
    public var remember: Bool

    public init(password: String, remember: Bool) {
        self.password = password
        self.remember = remember
    }
}

/// Questions the core asks the owner. The app shows alerts; tests answer from a script.
public protocol OwnerPrompting: Sendable {
    /// For `DuplicatePolicy.ask`.
    func duplicate(job: Job, existing: URL) async -> DuplicateChoice
    /// nil: the owner cancelled.
    func archivePassword(archiveName: String, previousWasWrong: Bool) async -> ArchivePasswordReply?
}

// MARK: - External tools

public enum ExternalTool: String, Sendable, CaseIterable {
    case ffmpeg, ffprobe
    case sevenZip = "7zz"
    case unar
    case bsdtar, ditto
}

public struct ToolLocation: Sendable, Equatable {
    public var path: String
    public var version: String?

    public init(path: String, version: String? = nil) {
        self.path = path
        self.version = version
    }
}

public protocol ToolLocating: Sendable {
    /// Discovery order of spec/08 section 5. nil when the tool is missing or does not run.
    func locate(_ tool: ExternalTool, preferredPath: String?) async -> ToolLocation?
}
