import Foundation
import MacDMModels
import MacDMStore

/// What is remembered about one feed, in `feeds/<id>.json`.
struct FeedState: Codable, Sendable, Equatable {
    static let maximumItems = 2_000
    static let maximumSeen = 10_000

    var version = 1
    /// False until the feed has been fetched successfully once.
    var initialised = false
    /// Consecutive failed checks, for the back-off.
    var failures = 0
    /// Newest first.
    var items: [FeedItem] = []
    /// Digests of the ids of dropped items, oldest first.
    var seen: [String] = []

    init() {}

    /// Everything has a default: a file that lacks a field must not cost the history, or old items
    /// would look new.
    init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        version = try c.decodeIfPresent(Int.self, forKey: .version) ?? 1
        failures = try c.decodeIfPresent(Int.self, forKey: .failures) ?? 0
        items = try c.decodeIfPresent([FeedItem].self, forKey: .items) ?? []
        seen = try c.decodeIfPresent([String].self, forKey: .seen) ?? []
        initialised = try c.decodeIfPresent(Bool.self, forKey: .initialised) ?? !(items.isEmpty && seen.isEmpty)
    }

    /// Replaces the items with those now in the feed followed by the older ones, and remembers the
    /// ids of whatever no longer fits.
    mutating func retain(current: [FeedItem]) {
        let ids = Set(current.map(\.id))
        let all = current + items.filter { !ids.contains($0.id) }
        items = Array(all.prefix(Self.maximumItems))
        let dropped = all.dropFirst(Self.maximumItems).reversed().map { FeedRules.digest($0.id) }
        guard !dropped.isEmpty else { return }
        let moved = Set(dropped)
        seen = Array((seen.filter { !moved.contains($0) } + dropped).suffix(Self.maximumSeen))
    }
}

struct FeedStore: Sendable {
    /// More than any state MacDM writes; a larger file is damaged.
    static let maximumBytes = 100 * 1024 * 1024

    var paths: AppPaths

    /// A missing or unreadable file gives a fresh state, which downloads nothing by itself.
    func load(_ id: Feed.ID) -> FeedState {
        let url = paths.feedItemsFile(id)
        let size = (try? url.resourceValues(forKeys: [.fileSizeKey]))?.fileSize
        guard let size, size <= Self.maximumBytes, let data = try? Data(contentsOf: url),
              let state = try? MacDMJSON.decoder().decode(FeedState.self, from: data) else { return FeedState() }
        return state
    }

    /// Readable by the owner only: item addresses may carry private tokens.
    func save(_ state: FeedState, for id: Feed.ID) throws {
        try FileManager.default.createDirectory(at: paths.feedsDirectory, withIntermediateDirectories: true)
        try AtomicFile.write(try MacDMJSON.encoder().encode(state), to: paths.feedItemsFile(id), permissions: 0o600)
    }

    func delete(_ id: Feed.ID) {
        try? FileManager.default.removeItem(at: paths.feedItemsFile(id))
    }
}
