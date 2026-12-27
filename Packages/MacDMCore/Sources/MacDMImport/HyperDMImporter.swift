import Foundation
import MacDMModels

/// Reads HyperDM's jobs and settings and adopts its partial files (spec/03). HyperDM's own files
/// are only ever opened for reading.
public actor HyperDMImporter {
    public init(environment: ImportEnvironment) { fatalError("WP3") }

    /// Whether there is a `state.json` to import.
    public nonisolated var isAvailable: Bool { fatalError("WP3") }

    /// Reads and maps everything. Writes nothing.
    public func makePlan() async throws -> ImportPlan { fatalError("WP3") }

    /// Carries out a plan. The stream ends after `.finished` or `.failed`.
    public func commit(_ plan: ImportPlan, options: ImportOptions) -> AsyncStream<ImportEvent> { fatalError("WP3") }

    public func lastReport() async -> ImportReport? { fatalError("WP3") }
}

public struct ImportEnvironment: Sendable {
    public var paths: AppPaths
    /// Existing jobs, to skip repeats.
    public var existingJobs: @Sendable () async -> [Job]
    /// Receives the imported jobs.
    public var inserter: any JobInserting
    public var resumeStore: any ResumeStoring
    public var secrets: any SecretStoring
    public var settings: any SettingsStoring
    /// `NSRunningApplication` lives in AppKit, so the app supplies the check.
    public var isHyperDMRunning: @Sendable () async -> Bool

    public init(paths: AppPaths, existingJobs: @escaping @Sendable () async -> [Job], inserter: any JobInserting,
                resumeStore: any ResumeStoring, secrets: any SecretStoring, settings: any SettingsStoring,
                isHyperDMRunning: @escaping @Sendable () async -> Bool) {
        self.paths = paths
        self.existingJobs = existingJobs
        self.inserter = inserter
        self.resumeStore = resumeStore
        self.secrets = secrets
        self.settings = settings
        self.isHyperDMRunning = isHyperDMRunning
    }
}

/// What an import would do. Nothing has been written yet.
public struct ImportPlan: Sendable {
    public var hyperDMWasRunning: Bool
    public var jobs: [PlannedJob]
    public var settings: Settings
    public var settingsImported: [String]
    public var settingsSkipped: [String]
    public var warnings: [String]
    /// Values with no place in MacDM, already stripped of licence and token fields.
    public var unmapped: [String: JSONValue]

    public init(hyperDMWasRunning: Bool, jobs: [PlannedJob], settings: Settings, settingsImported: [String] = [],
                settingsSkipped: [String] = [], warnings: [String] = [], unmapped: [String: JSONValue] = [:]) {
        self.hyperDMWasRunning = hyperDMWasRunning
        self.jobs = jobs
        self.settings = settings
        self.settingsImported = settingsImported
        self.settingsSkipped = settingsSkipped
        self.warnings = warnings
        self.unmapped = unmapped
    }
}

public struct PlannedJob: Sendable, Identifiable {
    public var job: Job
    public var secrets: JobSecrets
    public var action: PlannedAction
    public var warnings: [String]
    public var id: Job.ID { job.id }

    public init(job: Job, secrets: JobSecrets = JobSecrets(), action: PlannedAction, warnings: [String] = []) {
        self.job = job
        self.secrets = secrets
        self.action = action
        self.warnings = warnings
    }
}

public enum PlannedAction: Sendable, Equatable {
    /// "Import and continue from X of Y".
    case adopt(AdoptionCandidate)
    /// "Import, start from the beginning".
    case importFresh(reason: String)
    case skip(reason: String)
}

public struct AdoptionCandidate: Sendable, Equatable {
    public var partFile: URL
    public var metaFile: URL
    public var meta: HyperDMMeta
    /// Before rewinding to safe cursors.
    public var recordedBytes: Int64
    /// The volume cannot clone, so a full copy is needed; the owner must agree.
    public var needsFullCopy: Bool

    public init(partFile: URL, metaFile: URL, meta: HyperDMMeta, recordedBytes: Int64, needsFullCopy: Bool) {
        self.partFile = partFile
        self.metaFile = metaFile
        self.meta = meta
        self.recordedBytes = recordedBytes
        self.needsFullCopy = needsFullCopy
    }
}

public struct ImportOptions: Sendable, Equatable {
    public var importSettings: Bool
    /// On a repeat import, MacDM's settings are kept unless this is on.
    public var replaceExistingSettings: Bool
    public var adoptPartialFiles: Bool
    /// Jobs for which the owner agreed to a full copy.
    public var allowFullCopy: Set<Job.ID>

    public init(importSettings: Bool = true, replaceExistingSettings: Bool = false, adoptPartialFiles: Bool = true,
                allowFullCopy: Set<Job.ID> = []) {
        self.importSettings = importSettings
        self.replaceExistingSettings = replaceExistingSettings
        self.adoptPartialFiles = adoptPartialFiles
        self.allowFullCopy = allowFullCopy
    }
}

public enum ImportEvent: Sendable, Equatable {
    case adopting(Job.ID)
    case copying(Job.ID, fraction: Double)
    case finished(ImportReport)
    case failed(JobError)
}

public enum ImportError: Error, Sendable, Equatable {
    case notFound
    case unreadable(String)
}

/// `import/hyperdm-report.json`: names and sizes, never URLs, cookies, or headers.
public struct ImportReport: Codable, Sendable, Equatable {
    public enum Result: String, Codable, Sendable { case adopted, imported, skipped }

    public struct Entry: Codable, Sendable, Equatable {
        public var id: Job.ID
        public var name: String
        public var result: Result
        public var reason: String?
        public var adoptedBytes: Int64?
        public var rewoundBytes: Int64?
        public var warnings: [String]?

        public init(id: Job.ID, name: String, result: Result, reason: String? = nil, adoptedBytes: Int64? = nil,
                    rewoundBytes: Int64? = nil, warnings: [String]? = nil) {
            self.id = id
            self.name = name
            self.result = result
            self.reason = reason
            self.adoptedBytes = adoptedBytes
            self.rewoundBytes = rewoundBytes
            self.warnings = warnings
        }
    }

    public var date: Date
    public var hyperdmVersion: String?
    public var hyperdmWasRunning: Bool
    public var settingsImported: Int
    public var settingsSkipped: [String]
    public var jobs: [Entry]
    public var unmappedKeys: [String]
    public var warnings: [String]?

    public init(date: Date, hyperdmVersion: String?, hyperdmWasRunning: Bool, settingsImported: Int,
                settingsSkipped: [String], jobs: [Entry], unmappedKeys: [String], warnings: [String]? = nil) {
        self.date = date
        self.hyperdmVersion = hyperdmVersion
        self.hyperdmWasRunning = hyperdmWasRunning
        self.settingsImported = settingsImported
        self.settingsSkipped = settingsSkipped
        self.jobs = jobs
        self.unmappedKeys = unmappedKeys
        self.warnings = warnings
    }
}
