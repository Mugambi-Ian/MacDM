import Foundation
import MacDMModels
import MacDMStore
import Synchronization

/// Holds the blocklist, stores it, and has a new one fetched once a week. While it is being read after
/// a launch every peer is refused, so that none gets through in that time.
actor BlocklistKeeper {
    static let refreshInterval: TimeInterval = 7 * 24 * 3_600
    static let retryInterval: TimeInterval = 6 * 3_600

    typealias Fetch = @Sendable (_ url: URL, _ limit: Int) async throws -> Data

    /// Stored beside the list.
    private struct Record: Codable {
        var updatedAt: Date
        var rangeCount: Int
        var ignoredLines: Int
        /// nil: imported from a file.
        var url: String?
    }

    /// `unreadable`: there is a list, but nobody can say whom it blocks. Every peer is refused until there
    /// is a good one, or the owner removes it or turns the blocklist off.
    private enum Filter: Sendable { case off, loading, unreadable, list(IPBlocklist) }

    private let filter = Mutex(Filter.off)
    private let list: URL
    private let recordFile: URL
    private let time: TimeSource
    private let now: @Sendable () -> Date
    private let fetch: Fetch?
    /// The list in use has changed.
    private let changed: @Sendable () -> Void

    private var isEnabled = false
    private var address = ""
    private var record: Record?
    private var isBusy = 0
    /// The load that is running. One that a newer list has overtaken is of no interest to anybody.
    private var loadingGeneration: Int?
    private var lastError: BlocklistError?
    /// Why the stored list cannot be used. Shown before anything else that went wrong.
    private var unreadable: BlocklistError?
    private var loading: Task<Void, Never>?
    private var refreshing: Task<Void, Never>?
    private var lastAttempt: Date?
    /// Grows with each list that is taken: an older one that arrives late is dropped.
    private var generation = 0

    init(paths: AppPaths, time: TimeSource, now: @escaping @Sendable () -> Date, fetch: Fetch?, isEnabled: Bool, changed: @escaping @Sendable () -> Void) {
        list = paths.dataDirectory.appending(path: "blocklist.dat", directoryHint: .notDirectory)
        recordFile = paths.dataDirectory.appending(path: "blocklist.json", directoryHint: .notDirectory)
        self.time = time
        self.now = now
        self.fetch = fetch
        self.changed = changed
        if isEnabled { filter.withLock { $0 = .loading } }
    }

    nonisolated func blocks(_ address: PeerAddress) -> Bool {
        filter.withLock {
            switch $0 {
            case .off: false
            case .loading, .unreadable: true
            case .list(let list): list.contains(address)
            }
        }
    }

    nonisolated var isDecided: Bool {
        filter.withLock {
            switch $0 {
            case .off, .list: true
            case .loading, .unreadable: false
            }
        }
    }

    var status: BlocklistStatus {
        let record = record ?? loadRecord()
        return BlocklistStatus(rangeCount: record?.rangeCount ?? 0, ignoredLines: record?.ignoredLines ?? 0, updatedAt: record?.updatedAt, isBusy: isBusy > 0 || loadingGeneration == generation,
                               lastError: unreadable ?? lastError, refusesEverybody: unreadable != nil)
    }

    /// Returns when the list is in use.
    func apply(isEnabled: Bool, address: String) async {
        let address = address.trimmingCharacters(in: .whitespacesAndNewlines)
        if address != self.address { lastAttempt = nil }
        let isSame = isEnabled == self.isEnabled && address == self.address
        self.address = address
        if isEnabled != self.isEnabled {
            self.isEnabled = isEnabled
            loading?.cancel()
            generation += 1
            unreadable = nil
            if isEnabled {
                filter.withLock { $0 = .loading }
                loading = Task { [generation] in await self.load(generation) }
            } else {
                loading = nil
                filter.withLock { $0 = .off }
            }
        }
        await loading?.value
        guard !isSame else { return }
        refreshing?.cancel()
        refreshing = self.isEnabled && !self.address.isEmpty && fetch != nil ? Task { [weak self] in await self?.refreshWeekly() } : nil
    }

    func stop() {
        refreshing?.cancel()
        refreshing = nil
        loading?.cancel()
    }

    // MARK: The stored list

    private func loadRecord() -> Record? {
        (try? Data(contentsOf: recordFile)).flatMap { try? JSONDecoder().decode(Record.self, from: $0) }
    }

    private func load(_ generation: Int) async {
        loadingGeneration = generation
        defer { if loadingGeneration == generation { loadingGeneration = nil } }
        let (list, recordFile) = (list, recordFile)
        let result = await Self.offActor { () throws(BlocklistError) -> IPBlocklist? in
            guard FileManager.default.fileExists(atPath: list.path(percentEncoded: false)) else {
                // There was one.
                guard FileManager.default.fileExists(atPath: recordFile.path(percentEncoded: false)) else { return nil }
                throw .cannotRead
            }
            return try IPBlocklist(try Self.read(list))
        }
        guard generation == self.generation, isEnabled else { return }
        switch result {
        case .success(let found?): filter.withLock { $0 = .list(found) }
        case .success(nil): filter.withLock { $0 = .off }
        case .failure(let error):
            unreadable = error
            filter.withLock { $0 = .unreadable }
        }
        record = loadRecord()
        changed()
    }

    private static func read(_ file: URL) throws(BlocklistError) -> Data {
        guard let handle = try? FileHandle(forReadingFrom: file) else { throw .cannotRead }
        defer { try? handle.close() }
        guard let data = try? handle.read(upToCount: IPBlocklist.maximumFile + 1) else { throw .cannotRead }
        guard data.count <= IPBlocklist.maximumFile else { throw .tooLarge }
        return data
    }

    private static func offActor<T: Sendable>(_ work: @escaping @Sendable () throws(BlocklistError) -> T) async -> Result<T, BlocklistError> {
        await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                do throws(BlocklistError) { continuation.resume(returning: .success(try work())) } catch { continuation.resume(returning: .failure(error)) }
            }
        }
    }

    // MARK: New lists

    func importList(_ file: URL) async throws(BlocklistError) {
        try await take(url: nil) { () throws(BlocklistError) in try Self.read(file) }
    }

    /// Fetches the list from the owner's address now.
    func refresh() async throws(BlocklistError) {
        guard let fetch, let url = URL(string: address), ["http", "https"].contains(url.scheme?.lowercased()), url.host()?.isEmpty == false else {
            throw .invalidAddress
        }
        let address = address
        lastAttempt = now()
        isBusy += 1
        defer { isBusy -= 1 }
        do throws(BlocklistError) {
            let data: Data
            do { data = try await fetch(url, IPBlocklist.maximumFile) } catch { throw (error as? BlocklistError) ?? .notReachable }
            // The owner has entered another one meanwhile.
            guard address == self.address else { return }
            try await take(url: address) { () throws(BlocklistError) in data }
            lastError = nil
        } catch {
            if address == self.address { lastError = error }
            throw error
        }
    }

    private func take(url: String?, _ read: @escaping @Sendable () throws(BlocklistError) -> Data) async throws(BlocklistError) {
        isBusy += 1
        defer { isBusy -= 1 }
        let (data, new) = try await Self.offActor { () throws(BlocklistError) -> (Data, IPBlocklist) in
            let data = try read()
            return (data, try IPBlocklist(data))
        }.get()
        // What is still being loaded is out of date.
        generation += 1
        let record = Record(updatedAt: now(), rangeCount: new.rangeCount, ignoredLines: new.ignoredLines, url: url)
        do {
            try FileManager.default.createDirectory(at: list.deletingLastPathComponent(), withIntermediateDirectories: true,
                                                    attributes: [.posixPermissions: 0o700])
            try AtomicFile.write(data, to: list, permissions: 0o600)
            try AtomicFile.write(try JSONEncoder().encode(record), to: recordFile, permissions: 0o600)
        } catch { throw .cannotSave }
        self.record = record
        lastError = nil
        unreadable = nil
        guard isEnabled else { return }
        filter.withLock { $0 = .list(new) }
        changed()
    }

    func remove() {
        generation += 1
        // The record first: without it a missing list is no list, not a lost one.
        try? FileManager.default.removeItem(at: recordFile)
        try? FileManager.default.removeItem(at: list)
        record = nil
        lastError = nil
        unreadable = nil
        filter.withLock { $0 = .off }
    }

    private func refreshWeekly() async {
        while !Task.isCancelled {
            let stored = record?.url == address && unreadable == nil ? record?.updatedAt : nil
            let next = max(stored.map { $0 + Self.refreshInterval } ?? .distantPast, lastAttempt.map { $0 + Self.retryInterval } ?? .distantPast)
            let wait = next.timeIntervalSince(now())
            // A clock that was set back must not put it off for ever.
            guard wait <= 0 || wait > Self.refreshInterval else {
                guard (try? await time.sleep(.seconds(min(wait, 24 * 3_600)))) != nil else { return }
                continue
            }
            try? await refresh()
            // Not in a circle when the clock says something strange.
            guard (try? await time.sleep(.seconds(60))) != nil else { return }
        }
    }
}

/// Peers that lied, in all torrents together, until MacDM quits.
final class BanList: Sendable {
    static let maximum = 10_000

    private let peers = Mutex<[PeerAddress: Date]>([:])
    private let now: @Sendable () -> Date

    init(now: @escaping @Sendable () -> Date = { .now }) { self.now = now }

    var keys: Set<PeerAddress> { peers.withLock { Set($0.keys) } }
    /// `key`: a `banKey`.
    func contains(_ key: PeerAddress) -> Bool { peers.withLock { $0[key] != nil } }

    func insert(_ key: PeerAddress) {
        let now = now()
        peers.withLock { peers in
            if peers.count >= Self.maximum, let oldest = peers.min(by: { $0.value < $1.value })?.key { peers[oldest] = nil }
            peers[key] = now
        }
    }

    /// nil when it was not in.
    func remove(_ address: String) -> PeerAddress? {
        peers.withLock { peers in
            guard let key = peers.keys.first(where: { Self.text($0) == address }) else { return nil }
            peers[key] = nil
            return key
        }
    }

    private static func text(_ key: PeerAddress) -> String { key.port == 0 ? key.hostText : key.description }

    /// The latest first.
    var all: [BannedPeer] {
        peers.withLock { $0.map { BannedPeer(address: Self.text($0.key), bannedAt: $0.value) } }
            .sorted { ($1.bannedAt, $0.address) < ($0.bannedAt, $1.address) }
    }
}
