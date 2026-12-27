import Foundation
import MacDMModels

/// Reads HyperDM's jobs and settings and adopts its partial files (spec/03). HyperDM's own files
/// are only ever opened for reading.
public actor HyperDMImporter {
    private let environment: ImportEnvironment
    private let stateFile: URL
    private let hooks: ImportHooks
    private var isCommitting = false

    public init(environment: ImportEnvironment) {
        self.init(environment: environment, hooks: ImportHooks())
    }

    /// Reads a state file other than the one in HyperDM's folder.
    package init(environment: ImportEnvironment, stateFile: URL) {
        self.init(environment: environment, stateFile: stateFile, hooks: ImportHooks())
    }

    init(environment: ImportEnvironment, stateFile: URL? = nil, hooks: ImportHooks) {
        self.environment = environment
        self.stateFile = stateFile
            ?? environment.paths.hyperDMDirectory.appending(path: "state.json", directoryHint: .notDirectory)
        self.hooks = hooks
    }

    /// Whether there is a `state.json` to import.
    public nonisolated var isAvailable: Bool {
        FileManager.default.fileExists(atPath: stateFile.path(percentEncoded: false))
    }

    // MARK: Plan

    /// Reads and maps everything. Writes nothing.
    public func makePlan() async throws -> ImportPlan {
        let running = await environment.isHyperDMRunning()
        let state = try await HyperDMState.load(stateFile, sleep: hooks.sleep)
        let current = try await environment.settings.load()
        let existing = await environment.existingJobs()

        let mapping = SettingsMapping(state.root["settings"]?.objectValue ?? [:], extensions: state.root["extensions"], over: current)
        var plan = ImportPlan(hyperDMWasRunning: running, jobs: [], settings: mapping.settings, settingsImported: mapping.imported,
                              settingsSkipped: mapping.skipped, warnings: mapping.warnings, unmapped: mapping.unmapped)
        plan.settingsSecrets = mapping.secrets
        let fields = state.root["settings"]?.objectValue ?? [:], extensions = state.root["extensions"]
        plan.applySettings = { $0 = SettingsMapping(fields, extensions: extensions, over: $0).settings }

        let ignored: Set<String> = ["jobs", "settings", "extensions", "uploads"]
        for (key, value) in state.root where !ignored.contains(key) && !value.isBlank { plan.unmapped[key] = value }
        if state.root["settings"]?.objectValue == nil { plan.warnings.append("No settings were found.") }
        let entries = state.root["jobs"]?.arrayValue
        if entries == nil { plan.warnings.append("No list of downloads was found.") }

        var finder = PartialFinder(hooks: hooks, hyperDMDirectory: environment.paths.hyperDMDirectory)
        var known = KnownJobs(existing)
        var used = Set<Job.ID>()
        var queueIndex = existing.map(\.queueIndex).max() ?? -1
        var unreadable = 0
        for entry in entries ?? [] {
            guard case .object(let fields) = entry else {
                unreadable += 1
                continue
            }
            var mapped = MappedJob(fields, fallbackDirectory: mapping.settings.downloadDirectory, now: hooks.now())
            var action: PlannedAction
            if let reason = mapped.skipReason {
                action = .skip(reason: reason)
            } else if known.contains(mapped.job) {
                action = .skip(reason: "Already in MacDM")
            } else if known.isRepeatedInPlan(mapped.job) {
                action = .skip(reason: "Another download in the list has the same address")
            } else {
                if used.contains(mapped.job.id) {
                    mapped.job.id = UUID()
                    mapped.warnings.append("Another download had the same identifier, so a new one was made.")
                }
                known.add(mapped.job)
                queueIndex = queueIndex == .max ? .max : queueIndex + 1
                mapped.job.queueIndex = queueIndex
                action = .importFresh(reason: "It was already finished")
                if mapped.isUnfinished { action = Self.adoption(of: &mapped, finder: &finder, isRunning: running) }
            }
            used.insert(mapped.job.id)
            if case .skip = action { mapped.secrets = JobSecrets() }
            plan.unmapped.merge(mapped.unmapped) { first, _ in first }
            plan.jobs.append(PlannedJob(job: mapped.job, secrets: mapped.secrets, action: action, warnings: mapped.warnings))
        }
        if unreadable > 0 { plan.warnings.append("\(unreadable) entries in the list of downloads could not be read.") }
        plan.unmapped = HyperDMState.withoutCredentials(.object(plan.unmapped)).objectValue ?? [:]
        return plan
    }

    private static func adoption(of mapped: inout MappedJob, finder: inout PartialFinder, isRunning: Bool) -> PlannedAction {
        do throws(AdoptionRefusal) {
            let (candidate, warnings) = try finder.find(mapped.original)
            guard !isRunning else { throw .hyperDMRunning }
            mapped.warnings += warnings
            return .adopt(candidate)
        } catch {
            // While HyperDM runs its files keep changing, so any other reason may be out of date.
            return .importFresh(reason: (isRunning && error != .noPartialFile ? .hyperDMRunning : error).reason)
        }
    }

    /// The ids and addresses that an import must not add again.
    private struct KnownJobs {
        private var ids: Set<Job.ID>
        private var addresses: Set<String>
        private var planned: Set<String> = []

        init(_ jobs: [Job]) {
            ids = Set(jobs.map(\.id))
            addresses = Set(jobs.compactMap { $0.primaryURL?.absoluteString })
        }

        func contains(_ job: Job) -> Bool {
            ids.contains(job.id) || job.primaryURL.map { addresses.contains($0.absoluteString) } == true
        }
        func isRepeatedInPlan(_ job: Job) -> Bool { job.primaryURL.map { planned.contains($0.absoluteString) } == true }
        mutating func add(_ job: Job) { if let url = job.primaryURL { planned.insert(url.absoluteString) } }
    }

    // MARK: Commit

    /// Carries out a plan. The stream ends after `.finished` or `.failed`. The import runs to its
    /// end even if nobody listens.
    public func commit(_ plan: ImportPlan, options: ImportOptions) -> AsyncStream<ImportEvent> {
        let (stream, events) = AsyncStream.makeStream(of: ImportEvent.self)
        guard !isCommitting else {
            events.yield(.failed(JobError(code: "importRunning", message: "Another import is still running.")))
            events.finish()
            return stream
        }
        isCommitting = true
        Task {
            do {
                events.yield(.finished(try await perform(plan, options: options) { events.yield($0) }))
            } catch {
                events.yield(.failed(JobError(code: "importFailed", message: "The import could not be saved. Nothing was imported.")))
            }
            isCommitting = false
            events.finish()
        }
        return stream
    }

    private func perform(_ plan: ImportPlan, options: ImportOptions, send: @escaping @Sendable (ImportEvent) -> Void) async throws -> ImportReport {
        // Jobs may have been added since the plan was made.
        let existing = await environment.existingJobs()
        let known = KnownJobs(existing)
        let isRepeat = FileManager.default.fileExists(atPath: environment.paths.importReportFile.path(percentEncoded: false))
            || existing.contains { if case .hyperDM = $0.origin { true } else { false } }
        let appliesSettings = options.importSettings && (!isRepeat || options.replaceExistingSettings)

        let planned = plan.jobs.map { item in
            var item = item
            if case .skip = item.action { return item }
            if known.contains(item.job) { item.action = .skip(reason: "Already in MacDM") }
            return item
        }
        let undoSecrets = try storeSecrets(planned, settings: appliesSettings ? plan.settingsSecrets : nil)
        // Before anything is adopted: when this fails, no part file has been made yet.
        if appliesSettings {
            do { try await environment.settings.update(plan.applySettings) } catch {
                undoSecrets()
                throw error
            }
        }

        let adopter = Adopter(hooks: hooks, resumeStore: environment.resumeStore, isHyperDMRunning: environment.isHyperDMRunning)
        var jobs: [Job] = []
        var entries: [ImportReport.Entry] = []
        for item in planned {
            var job = item.job
            job.warnings += item.warnings
            var entry = ImportReport.Entry(id: job.id, name: job.name, result: .imported, warnings: item.warnings)
            switch item.action {
            case .skip(let reason):
                entry.result = .skipped
                entry.reason = reason
            case .importFresh(let reason):
                entry.reason = reason
                jobs.append(job)
            case .adopt(let candidate):
                do throws(AdoptionRefusal) {
                    guard options.adoptPartialFiles else { throw .notRequested }
                    send(.adopting(job.id))
                    let result = try await adopter.adopt(job, candidate, allowFullCopy: options.allowFullCopy.contains(job.id)) {
                        send(.copying(item.id, fraction: $0))
                    }
                    job = result.job
                    entry.result = .adopted
                    entry.adoptedBytes = result.adoptedBytes
                    entry.rewoundBytes = result.rewoundBytes
                } catch {
                    entry.reason = error.reason
                }
                jobs.append(job)
            }
            entries.append(entry)
        }

        if !jobs.isEmpty { await environment.inserter.insert(jobs) }

        var report = ImportReport(
            date: hooks.now().roundedToMilliseconds, hyperdmVersion: await environment.hyperDMVersion(), hyperdmWasRunning: plan.hyperDMWasRunning,
            settingsImported: appliesSettings ? plan.settingsImported.count : 0,
            settingsSkipped: appliesSettings ? plan.settingsSkipped : (plan.settingsImported + plan.settingsSkipped).sorted(),
            jobs: entries, unmappedKeys: plan.unmapped.keys.sorted(), warnings: plan.warnings)
        do {
            try write(plan.unmapped, to: environment.paths.importUnmappedFile)
        } catch {
            report.warnings?.append("The list of unmapped values could not be saved.")
        }
        do {
            try write(report, to: environment.paths.importReportFile)
        } catch {
            report.warnings?.append("This report could not be saved.")
        }
        return report
    }

    /// All or nothing: on any failure everything written so far is taken back. The result does that later.
    private func storeSecrets(_ jobs: [PlannedJob], settings: SettingsSecrets?) throws -> () -> Void {
        let store = environment.secrets
        var undo: [(key: SecretKey, value: String?)] = []
        func takeBack() { for step in undo.reversed() { try? store.set(step.value, for: step.key) } }
        func set(_ value: String?, for key: SecretKey) throws {
            undo.append((key, try store.get(key)))
            try store.set(value, for: key)
        }
        do {
            for item in jobs {
                if case .skip = item.action { continue }
                if let cookie = item.secrets.cookie { try set(cookie, for: .jobCookie(item.id)) }
                if let authorization = item.secrets.authorization { try set(authorization, for: .jobAuthorization(item.id)) }
            }
            if let settings {
                if settings.replacesProxy { try set(settings.proxyPassword, for: .proxyPassword) }
                if let url = settings.webhookURL { try set(url, for: .webhookURL) }
            }
        } catch {
            takeBack()
            throw error
        }
        return takeBack
    }

    // MARK: Report

    public func lastReport() async -> ImportReport? {
        let path = environment.paths.importReportFile.path(percentEncoded: false)
        guard let data = try? ReadOnlyFile(path: path).readAll(limit: HyperDMState.maximumFileSize) else { return nil }
        return try? MacDMJSON.decoder().decode(ImportReport.self, from: data)
    }

    private func write(_ value: some Encodable, to file: URL) throws {
        try FileManager.default.createDirectory(at: environment.paths.importDirectory, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        try hooks.writeFile(try MacDMJSON.encoder(pretty: true).encode(value), file, 0o600)
    }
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
    /// The installed HyperDM's version, for the report only. nil: unknown.
    public var hyperDMVersion: @Sendable () async -> String?

    public init(paths: AppPaths, existingJobs: @escaping @Sendable () async -> [Job], inserter: any JobInserting,
                resumeStore: any ResumeStoring, secrets: any SecretStoring, settings: any SettingsStoring,
                isHyperDMRunning: @escaping @Sendable () async -> Bool,
                hyperDMVersion: @escaping @Sendable () async -> String? = { nil }) {
        self.paths = paths
        self.existingJobs = existingJobs
        self.inserter = inserter
        self.resumeStore = resumeStore
        self.secrets = secrets
        self.settings = settings
        self.isHyperDMRunning = isHyperDMRunning
        self.hyperDMVersion = hyperDMVersion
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
    /// Not public: the preview has no use for them.
    var settingsSecrets = SettingsSecrets()
    /// Changes only what HyperDM has a value for. The settings may have changed since the preview.
    var applySettings: @Sendable (inout Settings) -> Void = { _ in }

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
