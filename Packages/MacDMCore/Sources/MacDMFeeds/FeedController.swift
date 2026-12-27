import Foundation
import MacDMModels

/// Checks feeds on schedule and submits new items (spec/10).
public actor FeedController {
    public init(environment: FeedEnvironment) { fatalError("WP24") }

    public func start() async { fatalError("WP24") }
    public func stop() async { fatalError("WP24") }
    public func events() -> AsyncStream<FeedEvent> { fatalError("WP24") }

    /// Test fetch for the Add Feed sheet. Stores nothing.
    public func preview(_ url: URL) async throws -> ParsedFeed { fatalError("WP24") }
    /// `downloadExisting`: queue the newest N items already in the feed; nil marks them all as seen.
    public func add(_ feed: Feed, downloadExisting: Int?) async throws { fatalError("WP24") }
    public func update(_ feed: Feed) async { fatalError("WP24") }
    public func remove(_ id: Feed.ID) async { fatalError("WP24") }
    public func refresh(_ id: Feed.ID) async { fatalError("WP24") }

    public func items(_ id: Feed.ID) async -> [FeedItem] { fatalError("WP24") }
    public func download(_ item: FeedItem.ID, in feed: Feed.ID) async -> [AddOutcome] { fatalError("WP24") }
    public func markAllSeen(_ id: Feed.ID) async { fatalError("WP24") }
}

public struct FeedEnvironment: Sendable {
    public var paths: AppPaths
    public var settings: any SettingsStoring
    public var queue: any DraftAccepting
    public var system: any SystemConditions
    public var clock: any Clock<Duration>
    /// Wall-clock time for `lastChecked`.
    public var now: @Sendable () -> Date

    public init(paths: AppPaths, settings: any SettingsStoring, queue: any DraftAccepting, system: any SystemConditions,
                clock: any Clock<Duration> = ContinuousClock(), now: @escaping @Sendable () -> Date = { .now }) {
        self.paths = paths
        self.settings = settings
        self.queue = queue
        self.system = system
        self.clock = clock
        self.now = now
    }
}

public enum FeedEvent: Sendable, Equatable {
    case feedChanged(Feed)
    case itemsChanged(Feed.ID)
}

public struct ParsedFeed: Sendable, Equatable {
    public var title: String
    /// `state` is `.new`, or `.skipped` for items with nothing to download.
    public var items: [FeedItem]

    public init(title: String, items: [FeedItem]) {
        self.title = title
        self.items = items
    }
}

public enum FeedError: Error, Sendable, Equatable {
    case notAFeed, tooLarge, malformed(String), httpStatus(Int), network(code: Int)
}

/// RSS 2.0, Atom 1.0, and RSS 1.0. External entities are never resolved.
public enum FeedParser {
    public static func parse(_ data: Data, feedID: Feed.ID, baseURL: URL) throws -> ParsedFeed { fatalError("WP24") }
}
