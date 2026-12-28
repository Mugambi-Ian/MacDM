import Foundation
import MacDMModels
import MacDMTorrent

public struct OtherAppEnvironment: Sendable {
    /// The home folder, or one that stands in for it.
    public var homeDirectory: URL
    public var paths: AppPaths
    /// Existing jobs, to skip repeats.
    public var existingJobs: @Sendable () async -> [Job]
    /// Receives the imported jobs.
    public var inserter: any JobInserting
    /// For downloads without a usable folder.
    public var downloadDirectory: @Sendable () async -> String
    /// Writes the list of downloads to the disk now. False when that is not known to have worked.
    public var saveList: @Sendable () async -> Bool

    public init(homeDirectory: URL, paths: AppPaths, existingJobs: @escaping @Sendable () async -> [Job], inserter: any JobInserting,
                downloadDirectory: @escaping @Sendable () async -> String, saveList: @escaping @Sendable () async -> Bool = { false }) {
        self.homeDirectory = homeDirectory
        self.paths = paths
        self.existingJobs = existingJobs
        self.inserter = inserter
        self.downloadDirectory = downloadDirectory
        self.saveList = saveList
    }
}

/// What the apps found on this Mac have. Nothing has been written yet.
public struct OtherAppScan: Sendable, Equatable {
    public struct Found: Sendable, Equatable, Identifiable {
        public var app: OtherApp
        public var counts: [OtherAppDownloadKind: Int]
        public var leftOut: [OtherAppLeftOutReason: Int]
        /// Why its list could not be read. The counts are then empty.
        public var problem: OtherAppProblem?
        public var id: OtherApp { app }

        public init(app: OtherApp, counts: [OtherAppDownloadKind: Int] = [:], leftOut: [OtherAppLeftOutReason: Int] = [:], problem: OtherAppProblem? = nil) {
            self.app = app
            self.counts = counts
            self.leftOut = leftOut
            self.problem = problem
        }
    }

    public var apps: [Found]

    public init(apps: [Found] = []) { self.apps = apps }
}

public enum OtherAppProgress: Sendable, Equatable {
    case reading(OtherApp)
    /// `fraction` is of all that is being imported.
    case adding(name: String, fraction: Double)
}

/// Names no links.
public struct OtherAppImportSummary: Sendable, Equatable {
    public var imported: [OtherAppDownloadKind: Int]
    /// Of the unfinished torrents, those of which MacDM took over the data. It is checked at the start.
    public var continued: Int
    /// Why the data of others was not taken over.
    public var notContinued: [String: Int]
    public var leftOut: [OtherAppLeftOutReason: Int]
    public var failures: [OtherApp: OtherAppProblem]
    public var total: Int { imported.values.reduce(0, +) }

    public init(imported: [OtherAppDownloadKind: Int] = [:], continued: Int = 0, notContinued: [String: Int] = [:],
                leftOut: [OtherAppLeftOutReason: Int] = [:], failures: [OtherApp: OtherAppProblem] = [:]) {
        self.imported = imported
        self.continued = continued
        self.notContinued = notContinued
        self.leftOut = leftOut
        self.failures = failures
    }
}

/// Reads the lists of other download managers and torrent apps (spec/15). Nothing of theirs is ever
/// written, moved or deleted, and no app is started, stopped or asked.
public actor OtherAppImporter {
    /// Jobs added in one import. A second import adds the rest.
    static let importLimit = 20_000

    private let environment: OtherAppEnvironment
    private let hooks: ImportHooks
    private let importLimit: Int
    private var hasRecovered = false

    public init(environment: OtherAppEnvironment) { self.init(environment: environment, hooks: ImportHooks()) }

    init(environment: OtherAppEnvironment, hooks: ImportHooks, importLimit: Int = OtherAppImporter.importLimit) {
        self.environment = environment
        self.hooks = hooks
        self.importLimit = importLimit
    }

    /// Which of the apps have a list here. Reads no list.
    public nonisolated func apps() -> [OtherApp] { OtherApp.allCases.filter { $0.reader(home: environment.homeDirectory).isPresent() } }

    // MARK: After a crash

    /// Takes back what an import had made when a crash or a power cut ended it: the copies of unfinished
    /// torrents and the torrents saved for MacDM's client, of downloads that the list does not have.
    /// Nothing of another app's is touched. Once in a run, before the first import; the app calls it
    /// when it has loaded the list.
    public func recover() async {
        guard !hasRecovered else { return }
        hasRecovered = true
        let journals = ImportJournal.leftBehind(environment.paths)
        guard !journals.isEmpty else { return }
        let jobs = await environment.existingJobs()
        let ids = Set(jobs.map(\.id))
        let hashes = Set(jobs.flatMap { $0.torrent?.knownHashes ?? [] })
        let inUse = Set(jobs.compactMap { $0.torrent?.path })
        let store = TorrentImportStore(paths: environment.paths)
        for journal in journals {
            for entry in journal.entries() where !ids.contains(entry.job) {
                if let copy = entry.copy, !inUse.contains(copy) { ImportJournal.takeBack(entry) }
                if let hash = entry.hash, !hashes.contains(hash.lowercased()) { store.delete(key: hash) }
            }
            journal.remove()
        }
    }

    // MARK: Scan

    /// Counts what each app has. Throws only when cancelled.
    public func scan(progress: @Sendable (OtherAppProgress) -> Void = { _ in }) async throws -> OtherAppScan {
        let known = Known(await environment.existingJobs())
        var result = OtherAppScan()
        for app in apps() {
            progress(.reading(app))
            var found = OtherAppScan.Found(app: app)
            // Each by itself: the owner may choose only one of two that have the same torrent.
            var known = known
            var kinds: [OtherAppDownloadKind?] = []
            let resolver = await resolver(app)
            do {
                try read(resolver) { _, item in
                    switch item {
                    case .failure(let left): found.leftOut[left.reason, default: 0] += 1
                    case .success(let item):
                        switch known.add(item) {
                        case .leftOut(let reason): found.leftOut[reason, default: 0] += 1
                        case .new: kinds.append(item.kind)
                        case .instead(let first, let others):
                            kinds[first] = item.kind
                            for other in others { kinds[other] = nil }
                            found.leftOut[.repeated, default: 0] += 1 + others.count
                        }
                    }
                }
                for case let kind? in kinds { found.counts[kind, default: 0] += 1 }
            } catch let problem as OtherAppProblem {
                found = OtherAppScan.Found(app: app, problem: problem)
            }
            result.apps.append(found)
        }
        return result
    }

    // MARK: Import

    private struct Item {
        var app: OtherApp
        var entry: AppEntry
        var created: Date
    }

    /// Adds what the chosen apps have. When it is cancelled nothing has been added, and nothing that was
    /// made for it is left. Everything unfinished arrives paused, and no torrent seeds.
    public func importDownloads(from chosen: Set<OtherApp>, progress: @Sendable (OtherAppProgress) -> Void = { _ in }) async throws -> OtherAppImportSummary {
        await recover()
        let existing = await environment.existingJobs()
        var known = Known(existing)
        var summary = OtherAppImportSummary()
        /// nil: not imported after all.
        var items: [Item?] = []
        var count = 0

        for app in apps() where chosen.contains(app) {
            progress(.reading(app))
            // An app that turns out to be unreadable halfway has given nothing.
            let before = (known, summary, items, count)
            let resolver = await resolver(app)
            do {
                try read(resolver) { entry, found in
                    guard case .success(let found) = found else {
                        if case .failure(let left) = found { summary.leftOut[left.reason, default: 0] += 1 }
                        return
                    }
                    let item = Item(app: app, entry: entry, created: found.job.createdAt)
                    switch known.add(found) {
                    case .leftOut(let reason): summary.leftOut[reason, default: 0] += 1
                    case .new:
                        let hasRoom = count < importLimit
                        if hasRoom { count += 1 } else { summary.leftOut[.tooMany, default: 0] += 1 }
                        items.append(hasRoom ? item : nil)
                    case .instead(let first, let others):
                        // Not when that one was too many.
                        if items[first] != nil { items[first] = item }
                        for other in others where items[other] != nil {
                            items[other] = nil
                            count -= 1
                        }
                        summary.leftOut[.repeated, default: 0] += 1 + others.count
                    }
                }
            } catch let problem as OtherAppProblem {
                (known, summary, items, count) = before
                summary.failures[app] = problem
            }
        }

        // In the order they were added there.
        let ordered = items.compactMap { $0 }.enumerated().sorted { ($0.element.created, $0.offset) < ($1.element.created, $1.offset) }.map(\.element)
        let journal = ImportJournal(paths: environment.paths)
        let jobs = try await make(ordered, after: existing.map(\.queueIndex).max() ?? -1, journal, &summary, progress)
        if !jobs.isEmpty { await environment.inserter.insert(jobs) }
        // From when the list is on the disk, it says what there is. Until then the journal does, and
        // the next launch goes by it.
        if jobs.isEmpty { journal.remove() } else if await environment.saveList() { journal.remove() }
        return summary
    }

    private func make(_ items: [Item], after last: Int, _ journal: ImportJournal, _ summary: inout OtherAppImportSummary,
                      _ progress: @Sendable (OtherAppProgress) -> Void) async throws -> [Job] {
        let store = TorrentImportStore(paths: environment.paths)
        let cloner = TorrentCloner(hooks: hooks)
        var copies: [TorrentCloner.Made] = []
        var saved: [TorrentDescription] = []
        var jobs: [(job: Job, kind: OtherAppDownloadKind, copy: TorrentCloner.Made?)] = []
        var index = last
        do {
            var resolvers: [OtherApp: OtherAppResolver] = [:]
            for (number, item) in items.enumerated() {
                try Task.checkCancellation()
                if number % 64 == 63 { await Task.yield() }
                let resolver = if let known = resolvers[item.app] { known } else { await self.resolver(item.app) }
                resolvers[item.app] = resolver
                // Again, because it is not kept in memory, and by what is there now.
                let found: OtherAppResolver.Found
                do throws(OtherAppResolver.LeftOut) { found = try resolver.resolve(item.entry) } catch let left {
                    summary.leftOut[left.reason, default: 0] += 1
                    continue
                }
                var job = found.job
                var made: TorrentCloner.Made?
                let fraction = Double(number) / Double(items.count)
                progress(.adding(name: job.name, fraction: fraction))
                if let torrent = found.torrent {
                    try journal.add(ImportJournal.Entry(job: job.id, hash: store.key(torrent.description)))
                    saved.append(torrent.description)
                    job.sources = [Source(url: try store.save(torrent.description, data: torrent.data))]
                    if let partial = found.partial {
                        do {
                            let (name, id) = (job.name, job.id)
                            let copy = try await cloner.clone(partial, for: job, record: { made in
                                do { try journal.add(copy: made.path, folder: made.folder, for: id) } catch {
                                    throw AdoptionRefusal(reason: "MacDM's own folder cannot be written to")
                                }
                            }, progress: { progress(.adding(name: name, fraction: fraction + $0 / Double(items.count))) })
                            copies.append(copy)
                            made = copy
                            try store.savePartial(torrent.description, job: job.id, path: copy.path, files: job.torrent?.files ?? [])
                            job.torrent?.path = copy.path
                            summary.continued += 1
                        } catch let refusal as AdoptionRefusal {
                            summary.notContinued[refusal.reason, default: 0] += 1
                        }
                    }
                }
                index = index == .max ? .max : index + 1
                job.queueIndex = index
                jobs.append((job, found.kind, made))
            }
            try Task.checkCancellation()
        } catch {
            for copy in copies { copy.delete() }
            // One that was added meanwhile by hand needs its torrent file.
            let hashes = await hashesInMacDM()
            for torrent in saved where hashes.isDisjoint(with: torrent.state.knownHashes) { store.delete(torrent) }
            journal.remove()
            throw error
        }
        let hashes = await hashesInMacDM()
        return jobs.compactMap { job, kind, copy in
            guard hashes.isDisjoint(with: job.torrent?.knownHashes ?? []) else {
                copy?.delete()
                if copy != nil { summary.continued -= 1 }
                summary.leftOut[.alreadyInMacDM, default: 0] += 1
                return nil
            }
            summary.imported[kind, default: 0] += 1
            return job
        }
    }

    private func hashesInMacDM() async -> Set<String> {
        Set(await environment.existingJobs().flatMap { $0.torrent?.knownHashes ?? [] })
    }

    // MARK: Reading

    private func resolver(_ app: OtherApp) async -> OtherAppResolver {
        let home = environment.homeDirectory
        let folders = OtherApp.allCases.map { home.appending(path: $0.folder, directoryHint: .isDirectory) }
        return OtherAppResolver(app: app, downloadDirectory: await environment.downloadDirectory(),
                                forbidden: OtherAppResolver.Places(folders + [environment.paths.dataDirectory]), now: hooks.now())
    }

    private func read(_ resolver: OtherAppResolver, _ body: (AppEntry, Result<OtherAppResolver.Found, OtherAppResolver.LeftOut>) -> Void) throws {
        try Task.checkCancellation()
        try resolver.app.reader(home: environment.homeDirectory).forEach { entry in
            autoreleasepool { body(entry, Result { () throws(OtherAppResolver.LeftOut) in try resolver.resolve(entry) }) }
        }
    }
}

/// What the list has already, and what this import has seen.
private struct Known {
    private let old: Set<String>
    private var seen: Set<String> = []
    /// Numbers of the unfinished ones, in the order in which they were new. A complete one takes their place.
    private var unfinished: [String: Int] = [:]
    private var replaced: Set<Int> = []
    private var count = 0
    private let downloads: KnownDownloads

    init(_ jobs: [Job]) {
        old = Set(jobs.flatMap { $0.torrent?.knownHashes ?? [] })
        downloads = KnownDownloads(jobs.filter { $0.torrent == nil })
    }

    static func marks(_ job: Job) -> [String] {
        if let torrent = job.torrent { return Array(torrent.knownHashes) }
        // The same link twice is two downloads when the app keeps them apart.
        return [(job.primaryURL?.absoluteString ?? "") + "\n" + (job.finalPath ?? job.destinationDirectory + "/" + job.name)]
    }

    enum Answer {
        case new
        case leftOut(OtherAppLeftOutReason)
        /// A complete one for the unfinished one with that number, and for others that are the same.
        case instead(Int, others: [Int])
    }

    mutating func add(_ found: OtherAppResolver.Found) -> Answer {
        let job = found.job
        if let torrent = job.torrent {
            if !old.isDisjoint(with: torrent.knownHashes) { return .leftOut(.alreadyInMacDM) }
        } else if let url = job.primaryURL,
                  downloads.contains(path: job.finalPath, link: Fingerprint(url.absoluteString), sizes: [job.totalBytes]) {
            return .leftOut(.alreadyInMacDM)
        }
        let marks = Self.marks(job)
        if found.kind == .finished || found.kind == .finishedTorrent {
            let same = Set(marks.compactMap { unfinished[$0] }).subtracting(replaced)
            if let first = same.min() {
                replaced.formUnion(same)
                seen.formUnion(marks)
                return .instead(first, others: same.filter { $0 != first })
            }
        }
        guard seen.isDisjoint(with: marks) else { return .leftOut(.repeated) }
        seen.formUnion(marks)
        if found.kind == .unfinished || found.kind == .unfinishedTorrent { for mark in marks { unfinished[mark] = count } }
        count += 1
        return .new
    }
}
