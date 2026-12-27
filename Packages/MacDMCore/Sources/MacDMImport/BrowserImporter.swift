import Foundation
import MacDMModels

public struct BrowserImportEnvironment: Sendable {
    /// `~/Library/Application Support`, or a folder that stands in for it.
    public var supportDirectory: URL
    /// MacDM's own data: nothing is downloaded into it.
    public var dataDirectory: URL
    /// The history is copied here to be read.
    public var temporaryDirectory: URL
    /// Existing jobs, to skip repeats.
    public var existingJobs: @Sendable () async -> [Job]
    /// Receives the imported jobs.
    public var inserter: any JobInserting
    public var resumeStore: any ResumeStoring
    /// For downloads without a usable folder.
    public var downloadDirectory: @Sendable () async -> String
    /// `NSRunningApplication` lives in AppKit, so the app supplies the check.
    public var isRunning: @Sendable (ChromiumBrowser) async -> Bool

    public init(supportDirectory: URL, dataDirectory: URL, temporaryDirectory: URL = .temporaryDirectory,
                existingJobs: @escaping @Sendable () async -> [Job], inserter: any JobInserting, resumeStore: any ResumeStoring,
                downloadDirectory: @escaping @Sendable () async -> String,
                isRunning: @escaping @Sendable (ChromiumBrowser) async -> Bool) {
        self.supportDirectory = supportDirectory
        self.dataDirectory = dataDirectory
        self.temporaryDirectory = temporaryDirectory
        self.existingJobs = existingJobs
        self.inserter = inserter
        self.resumeStore = resumeStore
        self.downloadDirectory = downloadDirectory
        self.isRunning = isRunning
    }
}

/// What is in the browsers' lists of downloads. Nothing has been written yet.
public struct BrowserScan: Sendable, Equatable {
    public struct Profile: Sendable, Equatable, Identifiable {
        public var profile: BrowserProfile
        public var counts: [BrowserDownloadKind: Int]
        /// Unfinished downloads whose partial file can be continued.
        public var continuable: Int
        public var leftOut: [BrowserLeftOutReason: Int]
        /// Why its history could not be read. The counts are then empty.
        public var problem: HistoryProblem?
        public var id: String { profile.id }

        public init(profile: BrowserProfile, counts: [BrowserDownloadKind: Int] = [:], continuable: Int = 0,
                    leftOut: [BrowserLeftOutReason: Int] = [:], problem: HistoryProblem? = nil) {
            self.profile = profile
            self.counts = counts
            self.continuable = continuable
            self.leftOut = leftOut
            self.problem = problem
        }

        public func count(_ kinds: Set<BrowserDownloadKind>) -> Int { kinds.reduce(0) { $0 + (counts[$1] ?? 0) } }
    }

    public var profiles: [Profile]
    /// Browsers with a data folder but no profile in it.
    public var withoutProfiles: [ChromiumBrowser]

    public init(profiles: [Profile], withoutProfiles: [ChromiumBrowser] = []) {
        self.profiles = profiles
        self.withoutProfiles = withoutProfiles
    }
}

public struct BrowserImportSelection: Sendable, Equatable {
    public var profiles: Set<BrowserProfile.ID>
    public var kinds: Set<BrowserDownloadKind>
    public var continuesPartialFiles: Bool

    public init(profiles: Set<BrowserProfile.ID>, kinds: Set<BrowserDownloadKind> = [.finished, .unfinished, .cancelled],
                continuesPartialFiles: Bool = true) {
        self.profiles = profiles
        self.kinds = kinds
        self.continuesPartialFiles = continuesPartialFiles
    }
}

public enum BrowserImportProgress: Sendable, Equatable {
    case reading(BrowserProfile, number: Int, of: Int)
    /// Copying the partial file of an unfinished download.
    case continuing(name: String, fraction: Double)
}

/// Names no links.
public struct BrowserImportSummary: Sendable, Equatable {
    public struct Failure: Sendable, Equatable {
        public var profile: BrowserProfile
        public var problem: HistoryProblem

        public init(profile: BrowserProfile, problem: HistoryProblem) {
            self.profile = profile
            self.problem = problem
        }
    }

    public var imported: [BrowserDownloadKind: Int]
    /// Of the unfinished ones, those that continue where the browser stopped.
    public var continued: Int
    public var continuedBytes: Int64
    /// Why other partial files are not continued.
    public var notContinued: [String: Int]
    public var leftOut: [BrowserLeftOutReason: Int]
    public var failures: [Failure]
    public var total: Int { imported.values.reduce(0, +) }

    public init(imported: [BrowserDownloadKind: Int] = [:], continued: Int = 0, continuedBytes: Int64 = 0,
                notContinued: [String: Int] = [:], leftOut: [BrowserLeftOutReason: Int] = [:], failures: [Failure] = []) {
        self.imported = imported
        self.continued = continued
        self.continuedBytes = continuedBytes
        self.notContinued = notContinued
        self.leftOut = leftOut
        self.failures = failures
    }
}

/// Reads the download lists of the Chrome family (spec/14). Of a browser's data only the profile
/// names and the two download tables are used, and nothing there is ever written.
public actor BrowserImporter {
    /// Jobs added in one import. A second import adds the rest.
    static let importLimit = 20_000

    private let environment: BrowserImportEnvironment
    private let hooks: ImportHooks
    private let importLimit: Int
    private let finder: BrowserFinder

    public init(environment: BrowserImportEnvironment) {
        self.init(environment: environment, hooks: ImportHooks())
    }

    init(environment: BrowserImportEnvironment, hooks: ImportHooks, importLimit: Int = BrowserImporter.importLimit) {
        self.environment = environment
        self.hooks = hooks
        self.importLimit = importLimit
        finder = BrowserFinder(supportDirectory: environment.supportDirectory)
    }

    /// Which browsers and profiles there are. Reads no history.
    public nonisolated func browsers() -> [FoundBrowser] { finder.browsers() }

    // MARK: Scan

    /// Counts what each profile has. Throws only when cancelled.
    public func scan(progress: @Sendable (BrowserImportProgress) -> Void = { _ in }) async throws -> BrowserScan {
        HistoryDatabase.removeLeftovers(in: environment.temporaryDirectory, now: hooks.now())
        let browsers = finder.browsers()
        let known = KnownDownloads(await environment.existingJobs())
        let profiles = browsers.flatMap(\.profiles)
        var result = BrowserScan(profiles: [], withoutProfiles: browsers.filter(\.profiles.isEmpty).map(\.browser))
        for (index, profile) in profiles.enumerated() {
            progress(.reading(profile, number: index + 1, of: profiles.count))
            var found = BrowserScan.Profile(profile: profile)
            do {
                found.leftOut = try await read(profile, known: known) { item in
                    found.counts[item.kind, default: 0] += 1
                    if case .success = item.partial { found.continuable += 1 }
                }
            } catch let problem as HistoryProblem {
                found = BrowserScan.Profile(profile: profile, problem: problem)
            }
            result.profiles.append(found)
        }
        return result
    }

    // MARK: Import

    private struct Entry {
        var kind: BrowserDownloadKind
        var job: Job
        var partial: Result<BrowserPartial.Candidate, AdoptionRefusal>?
        var browser: ChromiumBrowser

        var isComplete: Bool { kind == .finished || kind == .missingFile }
        /// By its link alone: two downloads can have been meant for one place.
        func isFetched(by known: KnownDownloads) -> Bool {
            job.primaryURL.map { known.contains(path: nil, link: Fingerprint($0.absoluteString), sizes: [job.totalBytes]) } ?? false
        }
    }

    /// Adds what was selected. When it is cancelled, or fails, nothing has been added and no copy of a
    /// partial file is left. Unfinished downloads arrive paused.
    public func importDownloads(_ selection: BrowserImportSelection,
                                progress: @Sendable (BrowserImportProgress) -> Void = { _ in }) async throws -> BrowserImportSummary {
        let existing = await environment.existingJobs()
        var known = KnownDownloads(existing)
        /// Of the profiles read so far. A finished download takes the place of one that is not.
        var unfinished = KnownDownloads([])
        var summary = BrowserImportSummary()
        var items: [Entry] = []

        let profiles = finder.browsers().flatMap(\.profiles).filter { selection.profiles.contains($0.id) }
        for (index, profile) in profiles.enumerated() {
            progress(.reading(profile, number: index + 1, of: profiles.count))
            var found: [Entry] = []
            var tooMany = 0
            do {
                let room = importLimit - items.count
                var leftOut = try await read(profile, known: known) { item in
                    guard selection.kinds.contains(item.kind) else { return }
                    if found.count < room {
                        found.append(Entry(kind: item.kind, job: item.makeJob(), partial: item.partial, browser: profile.browser))
                    } else {
                        tooMany += 1
                    }
                }
                if tooMany > 0 { leftOut[.tooMany, default: 0] += tooMany }
                summary.leftOut.merge(leftOut, uniquingKeysWith: +)
            } catch let problem as HistoryProblem {
                summary.failures.append(.init(profile: profile, problem: problem))
                continue
            }
            // The next profile may list the same downloads.
            let count = items.count + found.count
            found.removeAll { !$0.isComplete && $0.isFetched(by: unfinished) }
            let complete = KnownDownloads(found.filter(\.isComplete).map(\.job))
            items.removeAll { !$0.isComplete && $0.isFetched(by: complete) }
            for item in found { if item.isComplete { known.add(item.job) } else { unfinished.add(item.job) } }
            items += found
            if items.count < count { summary.leftOut[.alreadyInMacDM, default: 0] += count - items.count }
        }

        // In the order they were started.
        items.sort { $0.job.createdAt < $1.job.createdAt }
        var made: [(id: Job.ID, path: String)] = []
        do {
            let adopter = BrowserPartial(hooks: hooks, resumeStore: environment.resumeStore)
            for index in items.indices {
                try Task.checkCancellation()
                guard let partial = items[index].partial else { continue }
                do throws(AdoptionRefusal) {
                    let candidate = try partial.get()
                    guard selection.continuesPartialFiles else { throw .notRequested }
                    let name = items[index].job.name
                    progress(.continuing(name: name, fraction: 0))
                    let (job, path) = try await adopter.adopt(items[index].job, candidate, browser: items[index].browser) {
                        progress(.continuing(name: name, fraction: $0))
                    }
                    made.append((job.id, path))
                    items[index].job = job
                    summary.continued += 1
                    summary.continuedBytes += job.receivedBytes
                } catch {
                    summary.notContinued[error.reason, default: 0] += 1
                }
            }
            try Task.checkCancellation()
        } catch {
            for (id, path) in made {
                environment.resumeStore.delete(id)
                unlink(path)
            }
            throw error
        }

        var queueIndex = existing.map(\.queueIndex).max() ?? -1
        let jobs = items.map { entry in
            var job = entry.job
            queueIndex = queueIndex == .max ? .max : queueIndex + 1
            job.queueIndex = queueIndex
            return job
        }
        for entry in items { summary.imported[entry.kind, default: 0] += 1 }
        if !jobs.isEmpty { await environment.inserter.insert(jobs) }
        return summary
    }

    // MARK: Reading

    /// Goes through one profile's list. Returns how many entries were left out, and why.
    private func read(_ profile: BrowserProfile, known: KnownDownloads,
                      _ body: (HistoryItem) -> Void) async throws -> [BrowserLeftOutReason: Int] {
        let isRunning = await environment.isRunning(profile.browser)
        let downloadDirectory = await environment.downloadDirectory()
        try Task.checkCancellation()
        let file = finder.directory(of: profile).appending(path: "History", directoryHint: .notDirectory)
        let database: HistoryDatabase
        do {
            database = try HistoryDatabase(file, temporaryDirectory: environment.temporaryDirectory)
        } catch let error where !(error is HistoryProblem || error is CancellationError) {
            // The temporary folder could not be made.
            throw HistoryProblem.unreadable
        }
        let forbidden = ForbiddenPlaces(ChromiumBrowser.allCases.map { $0.dataDirectory(in: environment.supportDirectory) } + [environment.dataDirectory])
        var sorter = HistorySorter(browser: profile.browser, isRunning: isRunning, downloadDirectory: downloadDirectory,
                                   forbidden: forbidden, known: known, now: hooks.now())
        var leftOut: [BrowserLeftOutReason: Int] = [:]
        let beyond = try HistoryReader(database: database).forEach { row in
            switch sorter.sort(row) {
            case .item(let item): body(item)
            case .leftOut(let reason): leftOut[reason, default: 0] += 1
            }
        }
        if beyond > 0 { leftOut[.tooMany, default: 0] += beyond }
        return leftOut
    }
}
