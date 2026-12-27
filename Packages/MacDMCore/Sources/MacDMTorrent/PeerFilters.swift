import Foundation
import MacDMModels
import MacDMStore
import os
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

let torrentLog = Logger(subsystem: "local.macdm.app", category: "torrent")

/// Peers that are not let in, in all torrents together. Those that lied are forgotten when MacDM quits;
/// those that the owner banned are stored, and are in force again before the client talks to anybody.
final class BanList: Sendable {
    static let maximum = 10_000
    /// Of the owner's. Apart from the others, so that a swarm of liars cannot push them out.
    static let ownerMaximum = 2_000
    private static let maximumFile = 1 << 20

    private struct Stored: Codable {
        struct Ban: Codable {
            var address: String
            var bannedAt: Date
        }
        var version = 1
        var bans: [Ban] = []

        init(_ bans: [Ban]) { self.bans = bans }

        /// One that makes no sense does not cost the others.
        init(from decoder: any Decoder) throws {
            struct Lenient: Decodable {
                var ban: Ban?
                init(from decoder: any Decoder) throws { ban = try? Ban(from: decoder) }
            }
            let values = try decoder.container(keyedBy: CodingKeys.self)
            version = (try? values.decode(Int.self, forKey: .version)) ?? 1
            bans = ((try? values.decode([Lenient].self, forKey: .bans)) ?? []).compactMap(\.ban)
        }
    }

    private struct State {
        var liars: [PeerAddress: Date] = [:]
        var owners: [PeerAddress: Date] = [:]
    }

    private let state = Mutex(State())
    private let now: @Sendable () -> Date
    private let file: URL?
    private let note: @Sendable (String) -> Void
    /// One write at a time, and the last one wins.
    private let writer = DispatchQueue(label: "local.macdm.torrent.bans", qos: .utility)

    /// `file`: nil when nothing is stored. It is read before this returns.
    init(file: URL? = nil, now: @escaping @Sendable () -> Date = { .now },
         note: @escaping @Sendable (String) -> Void = { torrentLog.notice("\($0, privacy: .public)") }) {
        self.now = now
        self.file = file
        self.note = note
        guard let file, FileManager.default.fileExists(atPath: file.path(percentEncoded: false)) else { return }
        guard let data = TorrentFiles.read(file, limit: Self.maximumFile), let stored = try? JSONDecoder().decode(Stored.self, from: data) else {
            note("The stored bans could not be read. Nobody is banned until somebody is banned again.")
            return
        }
        state.withLock { state in
            for ban in stored.bans {
                guard let key = Self.key(ban.address) else { continue }
                state.owners[key] = max(ban.bannedAt, state.owners[key] ?? .distantPast)
            }
            limitOwners(&state)
        }
    }

    var keys: Set<PeerAddress> { state.withLock { Set($0.liars.keys).union($0.owners.keys) } }
    /// `key`: a `banKey`.
    func contains(_ key: PeerAddress) -> Bool { state.withLock { $0.liars[key] != nil || $0.owners[key] != nil } }

    /// It lied.
    func insert(_ key: PeerAddress) {
        let now = now()
        state.withLock { state in
            if state.liars.count >= Self.maximum, let oldest = state.liars.min(by: { $0.value < $1.value })?.key { state.liars[oldest] = nil }
            state.liars[key] = now
        }
    }

    /// The owner bans it. In force at once; stored when `save` returns.
    func insertForOwner(_ key: PeerAddress) {
        let now = now()
        state.withLock { state in
            state.owners[key] = now
            limitOwners(&state)
        }
    }

    private func limitOwners(_ state: inout State) {
        let excess = state.owners.count - Self.ownerMaximum
        guard excess > 0 else { return }
        for (key, _) in state.owners.sorted(by: { $0.value < $1.value }).prefix(excess) { state.owners[key] = nil }
        note("There are more than \(Self.ownerMaximum) bans. The oldest were dropped: \(excess).")
    }

    /// nil when it was not in.
    func remove(_ address: String) -> PeerAddress? {
        state.withLock { state in
            guard let key = state.owners.keys.first(where: { Self.text($0) == address }) ?? state.liars.keys.first(where: { Self.text($0) == address }) else { return nil }
            state.owners[key] = nil
            state.liars[key] = nil
            return key
        }
    }

    func save() async {
        guard let file else { return }
        await withCheckedContinuation { continuation in
            writer.async { [self] in
                let bans = state.withLock { $0.owners }.sorted { $0.value < $1.value }.map { Stored.Ban(address: Self.text($0.key), bannedAt: $0.value) }
                do { try TorrentFiles.write(try JSONEncoder().encode(Stored(bans)), to: file) } catch { note("The bans could not be saved. They last until MacDM quits.") }
                continuation.resume()
            }
        }
    }

    private static func text(_ key: PeerAddress) -> String { key.port == 0 ? key.hostText : key.description }
    private static func key(_ text: String) -> PeerAddress? { (PeerAddress(host: text, port: 0) ?? PeerAddress(text))?.banKey }

    /// The latest first. Who is banned for both reasons is the owner's.
    var all: [BannedPeer] {
        state.withLock { state in
            state.owners.map { BannedPeer(address: Self.text($0.key), bannedAt: $0.value, kind: .owner) }
                + state.liars.filter { state.owners[$0.key] == nil }.map { BannedPeer(address: Self.text($0.key), bannedAt: $0.value, kind: .badData) }
        }
        .sorted { ($1.bannedAt, $0.address) < ($0.bannedAt, $1.address) }
    }
}
