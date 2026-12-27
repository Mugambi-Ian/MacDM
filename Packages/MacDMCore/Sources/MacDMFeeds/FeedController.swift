import Foundation
import MacDMModels
import os

/// Checks feeds on schedule and submits new items (spec/10).
public actor FeedController {
    static let maximumConcurrentChecks = 2
    static let maximumBackOff: Duration = .seconds(24 * 3600)
    private static let log = Logger(subsystem: "local.macdm.app", category: "feeds")

    /// What tests replace.
    struct Options: Sendable {
        var fetcher = FeedFetcher()
        /// Spreads overdue checks after launch or wake.
        var jitter: @Sendable () -> Duration = { .milliseconds(Int.random(in: 0...60_000)) }
    }

    private let environment: FeedEnvironment
    private let options: Options
    private let store: FeedStore
    private let timeline: Timeline

    private var states: [Feed.ID: FeedState] = [:]
    private var listeners: [UUID: AsyncStream<FeedEvent>.Continuation] = [:]

    private var started = false
    /// nil until the first report arrives.
    private var network: NetworkState?
    /// As the system reported it, before the settings are applied.
    private var reportedNetwork: NetworkState?
    private var monitors: [Task<Void, Never>] = []
    /// When each enabled feed is next due, on the injected clock.
    private var due: [Feed.ID: Duration] = [:]
    private var checks: [Feed.ID: Task<Void, Never>] = [:]
    private var timer: (deadline: Duration, task: Task<Void, Never>)?
    private var activeSlots = 0
    private var slotWaiters: [CheckedContinuation<Void, Never>] = []
    private var lastSettingsWrite: Task<Void, Never>?

    public init(environment: FeedEnvironment) {
        self.init(environment: environment, options: Options())
    }

    init(environment: FeedEnvironment, options: Options) {
        self.environment = environment
        self.options = options
        store = FeedStore(paths: environment.paths)
        timeline = Timeline(environment.clock)
    }

    // MARK: Lifecycle

    public func start() async {
        guard !started else { return }
        started = true
        await plan()
        let network = environment.system.networkUpdates()
        let system = environment.system.systemEvents()
        monitors = [
            Task { [weak self] in
                for await state in network { await self?.networkChanged(state) }
            },
            Task { [weak self] in
                for await event in system where event == .didWake || event == .clockChanged {
                    await self?.plan()
                }
            },
        ]
    }

    public func stop() async {
        started = false
        for monitor in monitors { monitor.cancel() }
        monitors = []
        timer?.task.cancel()
        timer = nil
        due = [:]
        network = nil
        reportedNetwork = nil
        let running = Array(checks.values)
        for check in running { check.cancel() }
        for check in running { await check.value }
        for listener in listeners.values { listener.finish() }
        listeners = [:]
    }

    public func events() -> AsyncStream<FeedEvent> {
        let (stream, continuation) = AsyncStream<FeedEvent>.makeStream()
        let id = UUID()
        listeners[id] = continuation
        continuation.onTermination = { [weak self] _ in
            Task { await self?.forgetListener(id) }
        }
        return stream
    }

    private func forgetListener(_ id: UUID) { listeners[id] = nil }
    private func emit(_ event: FeedEvent) {
        for listener in listeners.values { listener.yield(event) }
    }

    // MARK: Commands

    /// Test fetch for the Add Feed sheet. Stores nothing.
    public func preview(_ url: URL) async throws -> ParsedFeed {
        let settings = await currentSettings()
        let response = try await options.fetcher.fetch(
            url, etag: nil, lastModified: nil, userAgent: settings.userAgent, proxy: settings.proxy,
            proxyBypass: settings.proxyBypass)
        guard let body = response.body else { throw FeedError.httpStatus(304) }
        return try await Self.parse(body, feedID: UUID(), baseURL: response.finalURL)
    }

    /// `downloadExisting`: queue the newest N items already in the feed; nil marks them all as seen.
    /// Nothing is stored when the first fetch fails.
    public func add(_ feed: Feed, downloadExisting: Int?) async throws {
        var feed = Self.normalised(feed)
        let settings = await currentSettings()
        await acquireSlot()
        let response: FeedFetcher.Response
        let parsed: ParsedFeed
        do {
            defer { releaseSlot() }
            response = try await options.fetcher.fetch(
                feed.url, etag: nil, lastModified: nil, userAgent: settings.userAgent, proxy: settings.proxy,
                proxyBypass: settings.proxyBypass)
            guard let body = response.body else { throw FeedError.httpStatus(304) }
            parsed = try await Self.parse(body, feedID: feed.id, baseURL: response.finalURL)
        }
        if let moved = response.movedTo { feed.url = Self.keepingSignIn(of: feed.url, on: moved) }
        if feed.title.isEmpty { feed.title = parsed.title.nonEmpty ?? feed.url.host() ?? "Feed" }
        feed.etag = response.etag
        feed.lastModified = response.lastModified
        feed.lastChecked = environment.now().roundedToMilliseconds
        feed.lastError = nil

        let added = feed
        states[added.id] = FeedState()
        await changeFeeds { feeds in
            feeds.removeAll { $0.id == added.id }
            feeds.append(added)
        }
        await apply(parsed, to: added, downloadExisting: downloadExisting)
        emit(.feedChanged(added))
        schedule(added, failures: 0)
    }

    /// Saves the owner's changes. What the last fetch learned is kept unless the address changed.
    public func update(_ feed: Feed) async {
        var feed = Self.normalised(feed)
        guard let old = await currentFeed(feed.id), feed.url.isWebURL else { return }
        if feed.url == old.url {
            feed.etag = old.etag
            feed.lastModified = old.lastModified
            feed.lastChecked = old.lastChecked
            feed.lastError = old.lastError
        } else {
            feed.etag = nil
            feed.lastModified = nil
            feed.lastChecked = nil
            feed.lastError = nil
            var state = state(feed.id)
            state.failures = 0
            commit(state, for: feed.id)
        }
        if feed.title.isEmpty { feed.title = old.title }
        let updated = feed
        await changeFeeds { feeds in
            if let index = feeds.firstIndex(where: { $0.id == updated.id }) { feeds[index] = updated }
        }
        emit(.feedChanged(updated))
        schedule(updated, failures: state(updated.id).failures)
    }

    public func remove(_ id: Feed.ID) async {
        await changeFeeds { $0.removeAll { $0.id == id } }
        checks[id]?.cancel()
        due[id] = nil
        states[id] = nil
        store.delete(id)
        arm()
        emit(.itemsChanged(id))
    }

    /// Checks one feed now, or waits for the check already under way.
    public func refresh(_ id: Feed.ID) async {
        await check(id).value
    }

    public func items(_ id: Feed.ID) async -> [FeedItem] {
        state(id).items
    }

    /// When the feed will next be checked; nil while it is disabled, being checked, or the
    /// controller is stopped.
    public func nextCheck(_ id: Feed.ID) -> Date? {
        guard let deadline = due[id], checks[id] == nil else { return nil }
        let remaining = max(.zero, deadline - timeline.now())
        return environment.now().addingTimeInterval(TimeInterval(remaining.components.seconds))
    }

    /// The "Download" button: queues an item whatever the filters say.
    public func download(_ item: FeedItem.ID, in feed: Feed.ID) async -> [AddOutcome] {
        guard let record = await currentFeed(feed),
              let found = state(feed).items.first(where: { $0.id == item }), !found.enclosures.isEmpty else { return [] }
        let outcomes = await queue([(found, found.enclosures)], from: record)
        return outcomes[found.id] ?? []
    }

    public func markAllSeen(_ id: Feed.ID) async {
        var state = state(id)
        for index in state.items.indices where state.items[index].state == .new {
            state.items[index].state = .seen
        }
        commit(state, for: id)
        emit(.itemsChanged(id))
    }

    // MARK: Scheduling

    /// Due times for every enabled feed, from when each was last checked. Used at start and wake.
    private func plan() async {
        guard started else { return }
        let feeds = await currentSettings().feeds
        guard started else { return }
        let now = timeline.now()
        let wall = environment.now()
        due = [:]
        for feed in feeds where feed.enabled {
            let delay = delay(for: feed, failures: state(feed.id).failures)
            guard let checked = feed.lastChecked else {
                due[feed.id] = now
                continue
            }
            // A last check in the future means the clock moved back.
            let elapsed = Duration.seconds(max(0, wall.timeIntervalSince(checked)))
            due[feed.id] = elapsed >= delay ? now + options.jitter() : now + (delay - elapsed)
        }
        arm()
    }

    private func schedule(_ feed: Feed, failures: Int) {
        due[feed.id] = started && feed.enabled ? timeline.now() + delay(for: feed, failures: failures) : nil
        arm()
    }

    /// The interval, doubled for each failure in a row, up to 24 hours.
    private func delay(for feed: Feed, failures: Int) -> Duration {
        let interval = Duration.seconds(Self.normalised(feed).intervalMinutes * 60)
        guard failures > 0 else { return interval }
        return max(interval, min(interval * (1 << min(failures, 16)), Self.maximumBackOff))
    }

    private var networkAllowsChecks: Bool {
        guard let network else { return false }
        return network.satisfied
    }

    /// Call when the owner's settings changed: they decide on which networks feeds are checked.
    public func settingsDidChange() async {
        if let reportedNetwork { await networkChanged(reportedNetwork) }
    }

    private func networkChanged(_ state: NetworkState) async {
        reportedNetwork = state
        let wasAllowed = networkAllowsChecks
        let first = network == nil
        let settings = await currentSettings()
        var effective = state
        effective.satisfied = state.satisfied
            && !(state.constrained && settings.pauseOnConstrainedNetwork)
            && !(state.expensive && settings.pauseOnExpensiveNetwork)
        network = effective
        guard networkAllowsChecks else {
            timer?.task.cancel()
            timer = nil
            return
        }
        // Back after an outage: do not check everything that fell due at the same moment.
        if !wasAllowed, !first {
            let now = timeline.now()
            for (id, deadline) in due where deadline <= now { due[id] = now + options.jitter() }
        }
        arm()
    }

    /// One timer, for the earliest feed that is due and not being checked.
    private func arm() {
        guard started, networkAllowsChecks,
              let next = due.filter({ checks[$0.key] == nil }).values.min() else {
            timer?.task.cancel()
            timer = nil
            return
        }
        if timer?.deadline == next { return }
        timer?.task.cancel()
        let sleep = timeline.sleeper(next)
        timer = (next, Task { [weak self] in
            do { try await sleep() } catch { return }
            await self?.fire()
        })
    }

    private func fire() {
        guard !Task.isCancelled else { return }
        timer = nil
        guard started, networkAllowsChecks else { return }
        let now = timeline.now()
        for (id, deadline) in due.sorted(by: { $0.value < $1.value }) where deadline <= now && checks[id] == nil {
            check(id)
        }
        arm()
    }

    /// True when nothing is being checked and nothing is due: what a test waits for.
    var isSettled: Bool {
        guard checks.isEmpty else { return false }
        guard started, networkAllowsChecks else { return true }
        let now = timeline.now()
        return due.values.allSatisfy { $0 > now }
    }

    /// False until the first network report after `start`.
    var knowsNetwork: Bool { !started || network != nil }

    // MARK: Checking

    @discardableResult
    private func check(_ id: Feed.ID) -> Task<Void, Never> {
        if let running = checks[id] { return running }
        let task = Task {
            await self.performCheck(id)
            self.checks[id] = nil
            self.arm()
        }
        checks[id] = task
        return task
    }

    private func performCheck(_ id: Feed.ID) async {
        await acquireSlot()
        defer { releaseSlot() }
        let settings = await currentSettings()
        guard !Task.isCancelled, let feed = settings.feeds.first(where: { $0.id == id }) else {
            due[id] = nil
            return
        }
        // Without stored items, ask for the whole document again.
        let conditional = state(id).initialised
        let outcome: Result<(FeedFetcher.Response, ParsedFeed?), FeedError>
        do {
            let response = try await options.fetcher.fetch(
                feed.url, etag: conditional ? feed.etag : nil, lastModified: conditional ? feed.lastModified : nil,
                userAgent: settings.userAgent, proxy: settings.proxy, proxyBypass: settings.proxyBypass)
            var parsed: ParsedFeed?
            if let body = response.body {
                parsed = try await Self.parse(body, feedID: id, baseURL: response.finalURL)
            }
            outcome = .success((response, parsed))
        } catch {
            outcome = .failure(error)
        }
        // Removed, or pointed somewhere else, while the request was out.
        guard !Task.isCancelled, var current = await currentFeed(id), current.url == feed.url else { return }

        current.lastChecked = environment.now().roundedToMilliseconds
        var failures = 0
        var disable = false
        switch outcome {
        case .success(let (response, parsed)):
            current.lastError = nil
            if let moved = response.movedTo { current.url = Self.keepingSignIn(of: feed.url, on: moved) }
            if let parsed {
                if current.title.isEmpty { current.title = parsed.title }
                await apply(parsed, to: current, downloadExisting: nil)
                current.etag = response.etag
                current.lastModified = response.lastModified
            }
            // Removed while the queue was busy.
            guard states[id] != nil else { return }
            var state = state(id)
            state.failures = 0
            commit(state, for: id)
        case .failure(let error):
            current.lastError = Self.message(for: error, host: feed.url.host() ?? "the server")
            var state = state(id)
            state.failures = min(state.failures + 1, 32)
            failures = state.failures
            commit(state, for: id)
            disable = error == .httpStatus(410)
            Self.log.notice("Feed check failed for \(feed.url.host() ?? "?", privacy: .private)")
        }

        let checked = current
        let gone = disable
        let oldURL = feed.url
        let oldTitle = feed.title
        let feeds = await changeFeeds { feeds in
            // Only what the fetch learned, so that an edit made meanwhile survives.
            guard let index = feeds.firstIndex(where: { $0.id == id && $0.url == oldURL }) else { return }
            feeds[index].url = checked.url
            if feeds[index].title == oldTitle { feeds[index].title = checked.title }
            feeds[index].etag = checked.etag
            feeds[index].lastModified = checked.lastModified
            feeds[index].lastChecked = checked.lastChecked
            feeds[index].lastError = checked.lastError
            if gone { feeds[index].enabled = false }
        }
        guard let saved = feeds?.first(where: { $0.id == id }), !Task.isCancelled else { return }
        emit(.feedChanged(saved))
        schedule(saved, failures: failures)
    }

    private func acquireSlot() async {
        if activeSlots < Self.maximumConcurrentChecks {
            activeSlots += 1
            return
        }
        // The slot passes straight from the check that releases it.
        await withCheckedContinuation { slotWaiters.append($0) }
    }

    private func releaseSlot() {
        if slotWaiters.isEmpty {
            activeSlots -= 1
        } else {
            slotWaiters.removeFirst().resume()
        }
    }

    /// Off the actor: a large document takes a while.
    @concurrent
    private static func parse(_ data: Data, feedID: Feed.ID, baseURL: URL) async throws(FeedError) -> ParsedFeed {
        try FeedParser.parsed(data, feedID: feedID, baseURL: baseURL)
    }

    // MARK: Deciding (spec/10 section 4)

    private func apply(_ parsed: ParsedFeed, to feed: Feed, downloadExisting: Int?) async {
        var state = state(feed.id)
        let known = Dictionary(state.items.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        let seen = Set(state.seen)
        let first = !state.initialised

        // Newest first; undated items keep their place in the document.
        var current = parsed.items.enumerated().sorted { a, b in
            let (x, y) = (a.element.published ?? .distantFuture, b.element.published ?? .distantFuture)
            return x == y ? a.offset < b.offset : x > y
        }.map(\.element)

        var fresh: [Int] = []
        for index in current.indices {
            let item = current[index]
            if var old = known[item.id] {
                // It has a file now that it did not have before.
                if old.state == .skipped(reason: FeedRules.noFile), !item.enclosures.isEmpty, !first {
                    fresh.append(index)
                    continue
                }
                // The address may have a new token; what happened to the item stays.
                old.title = item.title
                old.link = item.link
                old.published = item.published
                old.enclosures = item.enclosures
                current[index] = old
            } else if seen.contains(FeedRules.digest(item.id)) {
                current[index].state = item.enclosures.isEmpty ? .skipped(reason: FeedRules.noFile) : .seen
            } else {
                fresh.append(index)
            }
        }

        // Indices rise from newest to oldest.
        var passing: [(Int, [Enclosure])] = []
        for index in fresh where !current[index].enclosures.isEmpty {
            if first, downloadExisting == nil {
                current[index].state = .seen
                continue
            }
            let verdict = FeedRules.judge(current[index], by: feed)
            if let reason = verdict.reason {
                current[index].state = first ? .seen : .skipped(reason: reason)
            } else if !first, !feed.autoDownload {
                current[index].state = .new
            } else {
                passing.append((index, verdict.enclosures))
            }
        }
        let limit = first ? downloadExisting : feed.keepLatest
        let chosen = passing.prefix(max(0, limit ?? passing.count))
        for (index, _) in passing.dropFirst(chosen.count) { current[index].state = .seen }
        for (index, _) in chosen { current[index].state = .new }

        state.initialised = true
        state.retain(current: current)
        commit(state, for: feed.id, persist: chosen.isEmpty)
        if !chosen.isEmpty {
            // Oldest first, so that the queue runs them in the order they were published.
            _ = await queue(chosen.reversed().map { (current[$0.0], $0.1) }, from: feed)
        }
        emit(.itemsChanged(feed.id))
    }

    /// Submits the files of each item in one call and records what became of the items.
    private func queue(_ wanted: [(FeedItem, [Enclosure])], from feed: Feed) async -> [FeedItem.ID: [AddOutcome]] {
        let settings = await currentSettings()
        let destination = FeedRules.destination(for: feed, downloadDirectory: settings.downloadDirectory)
        if feed.subfolderPerFeed, let destination {
            // Only the feed's own folder: a missing parent may be a drive that is not connected.
            try? FileManager.default.createDirectory(atPath: destination, withIntermediateDirectories: false)
        }
        var drafts: [JobDraft] = []
        var owners: [(item: FeedItem.ID, torrent: Bool)] = []
        var refused: [FeedItem.ID] = []
        for (item, enclosures) in wanted {
            for enclosure in enclosures {
                if enclosure.url.isWebURL, enclosure.url.isNearer(than: feed.url) {
                    refused.append(item.id)
                    continue
                }
                drafts.append(FeedRules.draft(for: enclosure, of: item, in: feed, destination: destination))
                owners.append((item.id, FeedRules.isTorrent(enclosure)))
            }
        }
        var outcomes = drafts.isEmpty ? [] : await environment.queue.submit(drafts)
        for item in refused {
            owners.append((item, false))
            outcomes.append(.rejected(JobError(code: "nearerAddress", message: FeedRules.nearerAddress)))
        }

        var results: [FeedItem.ID: [AddOutcome]] = [:]
        var newStates: [FeedItem.ID: ItemState] = [:]
        for (owner, outcome) in zip(owners, outcomes) {
            results[owner.item, default: []].append(outcome)
            switch outcome {
            case .added(let job), .duplicate(let job), .duplicateCompleted(let job):
                if case .queued = newStates[owner.item] { continue }
                newStates[owner.item] = .queued(jobID: job)
            case .rejected(let error):
                if case .queued = newStates[owner.item] { continue }
                // A failure of the moment leaves the item waiting for the owner.
                newStates[owner.item] = ["shuttingDown", "secretStoreFailed"].contains(error.code) ? .new
                    : .skipped(reason: owner.torrent ? FeedRules.torrentUnsupported : error.message)
            }
        }
        // Removed while the queue was busy.
        guard states[feed.id] != nil else { return results }
        var state = state(feed.id)
        for index in state.items.indices {
            if let new = newStates[state.items[index].id] { state.items[index].state = new }
        }
        commit(state, for: feed.id)
        emit(.itemsChanged(feed.id))
        return results
    }

    // MARK: State and settings

    private func state(_ id: Feed.ID) -> FeedState {
        if let state = states[id] { return state }
        let state = store.load(id)
        states[id] = state
        return state
    }

    private func commit(_ state: FeedState, for id: Feed.ID, persist: Bool = true) {
        states[id] = state
        guard persist else { return }
        do {
            try store.save(state, for: id)
        } catch {
            Self.log.error("Could not save the items of a feed")
        }
    }

    private func currentSettings() async -> Settings {
        (try? await environment.settings.load()) ?? Settings(paths: environment.paths)
    }

    private func currentFeed(_ id: Feed.ID) async -> Feed? {
        await lastSettingsWrite?.value
        return await currentSettings().feeds.first { $0.id == id }
    }

    /// Changes to the feed list run one after another, so that none overwrites another. Settings
    /// that cannot be read are left alone.
    @discardableResult
    private func changeFeeds(_ change: @escaping @Sendable (inout [Feed]) -> Void) async -> [Feed]? {
        let previous = lastSettingsWrite
        let store = environment.settings
        let task = Task<[Feed]?, Never> {
            await previous?.value
            return try? await store.update { change(&$0.feeds) }.feeds
        }
        lastSettingsWrite = Task { _ = await task.value }
        return await task.value
    }

    private static func normalised(_ feed: Feed) -> Feed {
        var feed = feed
        let allowed = Feed.allowedIntervals
        feed.intervalMinutes = min(max(feed.intervalMinutes, allowed.lowerBound), allowed.upperBound)
        return feed
    }

    /// A permanent redirect replaces the address; a sign-in typed into the old one is kept only
    /// for the same host.
    private static func keepingSignIn(of old: URL, on new: URL) -> URL {
        guard old.host()?.lowercased() == new.host()?.lowercased(), old.scheme == "http" || new.scheme == "https",
              let before = URLComponents(url: old, resolvingAgainstBaseURL: true), before.user != nil,
              var after = URLComponents(url: new, resolvingAgainstBaseURL: true) else { return new }
        after.percentEncodedUser = before.percentEncodedUser
        after.percentEncodedPassword = before.percentEncodedPassword
        return after.url ?? new
    }

    /// For `lastError`: names the host only, never the address.
    static func message(for error: FeedError, host: String) -> String {
        switch error {
        case .notAFeed: "\(host) did not return a feed."
        case .tooLarge: "The feed from \(host) is larger than 10 MB."
        case .malformed(let why): "The feed from \(host) could not be read: \(why)."
        case .httpStatus(410): "\(host) says the feed is gone. Checking has been turned off."
        case .httpStatus(let status): "\(host) answered with status \(status)."
        case .nearerAddress: "\(host) redirects to an address on your network or this Mac, which feeds from elsewhere may not do."
        case .network(let code) where code == URLError.timedOut.rawValue: "\(host) did not answer in time."
        case .network(let code): "Could not reach \(host) (network error \(code))."
        }
    }
}

/// An injected clock seen as time passed since the controller was made.
private struct Timeline: Sendable {
    let now: @Sendable () -> Duration
    /// A sleep until that time, whose deadline is fixed when this is called.
    let sleeper: @Sendable (Duration) -> @Sendable () async throws -> Void

    init(_ clock: any Clock<Duration>) {
        func make<C: Clock>(_ clock: C) -> Timeline where C.Duration == Duration {
            let origin = clock.now
            return Timeline(now: { origin.duration(to: clock.now) }, sleeper: { offset in
                let deadline = origin.advanced(by: offset)
                return { try await clock.sleep(until: deadline, tolerance: nil) }
            })
        }
        self = make(clock)
    }

    private init(now: @escaping @Sendable () -> Duration,
                 sleeper: @escaping @Sendable (Duration) -> @Sendable () async throws -> Void) {
        self.now = now
        self.sleeper = sleeper
    }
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
    /// A redirect to the local network or this Mac, by a feed from farther away. It was not followed.
    case nearerAddress
}

/// RSS 2.0, Atom 1.0, and RSS 1.0. External entities are never resolved.
public enum FeedParser {
    public static func parse(_ data: Data, feedID: Feed.ID, baseURL: URL) throws -> ParsedFeed {
        try parsed(data, feedID: feedID, baseURL: baseURL)
    }

    static func parsed(_ data: Data, feedID: Feed.ID, baseURL: URL) throws(FeedError) -> ParsedFeed {
        let feed = try SyndicationFeed.parse(data, baseURL: baseURL)
        var ids = Set<String>()
        let items: [FeedItem] = feed.entries.compactMap { entry in
            guard let identifier = entry.identifier else { return nil }
            let id = FeedRules.boundedID(identifier)
            guard ids.insert(id).inserted else { return nil }
            return FeedItem(id: id, feedID: feedID, title: entry.title, link: entry.link,
                            published: entry.published.map(\.roundedToMilliseconds), enclosures: entry.enclosures,
                            state: entry.enclosures.isEmpty ? .skipped(reason: FeedRules.noFile) : .new)
        }
        return ParsedFeed(title: feed.title, items: items)
    }
}
