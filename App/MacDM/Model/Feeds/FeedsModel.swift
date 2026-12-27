import Foundation
import MacDMFeeds
import MacDMModels
import Observation

/// What the queue knows about a queued item's download.
struct FeedJobState: Equatable, Sendable {
    var status: JobStatus
    var fraction: Double?
    var finalPath: String?
}

/// The feeds as the windows show them, fed by the controller's event stream (spec/10 section 5).
@Observable @MainActor
final class FeedsModel {
    private(set) var feeds: [Feed] = []
    private(set) var items: [Feed.ID: [FeedItem]] = [:]
    private(set) var nextChecks: [Feed.ID: Date] = [:]
    private(set) var refreshing: Set<Feed.ID> = []

    /// Non-nil while the add or edit sheet is up.
    var editor: FeedForm?
    /// The feed awaiting confirmation of "Remove…".
    var removal: Feed?

    /// The integrator copies the list into the app's own settings here, so that saving another
    /// setting does not write back an old list of feeds.
    @ObservationIgnored var feedsDidChange: (@MainActor ([Feed]) -> Void)?

    /// Set by the app, whose clipboard watcher has to know what MacDM itself copied.
    @ObservationIgnored var copyText: @MainActor (String) -> Void = { _ in }
    @ObservationIgnored var openFile: @MainActor (URL) -> Void = { _ in }

    let controller: FeedController
    let settings: any SettingsStoring
    /// Connected to the app's job list; nil for a job that was removed.
    @ObservationIgnored private let jobState: @MainActor (Job.ID) -> FeedJobState?
    @ObservationIgnored private var listener: Task<Void, Never>?

    init(controller: FeedController, settings: any SettingsStoring,
         jobState: @escaping @MainActor (Job.ID) -> FeedJobState?) {
        self.controller = controller
        self.settings = settings
        self.jobState = jobState
    }

    /// Call once, after the settings have loaded.
    func start() async {
        let events = await controller.events()
        listener = Task { [weak self] in
            for await event in events { await self?.receive(event) }
        }
        await reload()
        await controller.start()
    }

    func stop() async {
        listener?.cancel()
        listener = nil
        await controller.stop()
    }

    private func receive(_ event: FeedEvent) async {
        switch event {
        case .feedChanged(let feed):
            await reloadFeeds()
            nextChecks[feed.id] = await controller.nextCheck(feed.id)
        case .itemsChanged(let id):
            items[id] = await controller.items(id)
        }
    }

    private func reloadFeeds() async {
        guard let loaded = try? await settings.load().feeds else { return }
        feeds = loaded
        feedsDidChange?(loaded)
    }

    func reload() async {
        await reloadFeeds()
        for feed in feeds {
            items[feed.id] = await controller.items(feed.id)
            nextChecks[feed.id] = await controller.nextCheck(feed.id)
        }
    }

    // MARK: Reading

    func feed(_ id: Feed.ID) -> Feed? { feeds.first { $0.id == id } }

    /// Items waiting for the owner: the sidebar badge.
    func newCount(_ id: Feed.ID) -> Int { items[id]?.count { $0.state == .new } ?? 0 }

    func stateText(_ item: FeedItem) -> String {
        switch item.state {
        case .new: return String(localized: "New")
        case .seen: return String(localized: "Seen")
        case .skipped(let reason): return String(localized: "Skipped: \(reason)")
        case .queued(let id):
            guard let job = jobState(id) else { return String(localized: "Removed from the list") }
            switch job.status {
            case .completed: return String(localized: "Downloaded")
            case .failed: return String(localized: "Failed")
            case .paused: return String(localized: "Paused")
            case .queued, .waiting: return String(localized: "Queued")
            case .processing: return String(localized: "Processing")
            case .running:
                guard let fraction = job.fraction else { return String(localized: "Downloading") }
                return String(localized: "Downloading \(Format.percent(fraction))")
            }
        }
    }

    /// The file of a finished download.
    func downloadedFile(_ item: FeedItem) -> URL? {
        guard case .queued(let id) = item.state, let job = jobState(id), job.status == .completed,
              let path = job.finalPath else { return nil }
        return URL(filePath: path)
    }

    /// Whether "Download" would do something: there is a file, and no job for it in the list.
    func canDownload(_ item: FeedItem) -> Bool {
        if item.enclosures.isEmpty { return false }
        if case .queued(let id) = item.state { return jobState(id) == nil }
        return true
    }

    // MARK: Actions

    func refresh(_ id: Feed.ID) {
        guard refreshing.insert(id).inserted else { return }
        Task {
            await controller.refresh(id)
            refreshing.remove(id)
            nextChecks[id] = await controller.nextCheck(id)
        }
    }

    /// Double-click: opens a downloaded file, otherwise queues the item.
    func activate(_ item: FeedItem) {
        if let file = downloadedFile(item) {
            openFile(file)
        } else if canDownload(item) {
            download([item])
        }
    }

    func download(_ items: [FeedItem]) {
        Task {
            for item in items where canDownload(item) {
                _ = await controller.download(item.id, in: item.feedID)
            }
        }
    }

    func markAllSeen(_ id: Feed.ID) {
        Task { await controller.markAllSeen(id) }
    }

    func setEnabled(_ enabled: Bool, for feed: Feed) {
        var feed = feed
        feed.enabled = enabled
        Task { await controller.update(feed) }
    }

    func copyLink(_ feed: Feed) {
        copyText(feed.url.absoluteString)
    }

    func remove(_ feed: Feed) {
        Task {
            await controller.remove(feed.id)
            items[feed.id] = nil
            nextChecks[feed.id] = nil
            await reloadFeeds()
        }
    }

    // MARK: Editor

    /// File > Add Feed…, the sidebar's menu, or a link dropped on the Feeds section.
    func presentAdd(_ link: URL? = nil) {
        editor = FeedForm(adding: link)
    }

    func presentEdit(_ feed: Feed) {
        editor = FeedForm(editing: feed)
    }

    /// Adds or saves. A failed first fetch is shown in the sheet, which stays open.
    func save(_ form: FeedForm) async {
        guard let feed = form.feed else { return }
        do {
            if form.isNew {
                try await controller.add(feed, downloadExisting: form.downloadExisting ? form.newest : nil)
            } else {
                await controller.update(feed)
            }
            editor = nil
            await reload()
        } catch {
            form.test = .failed(FeedForm.message(for: error))
        }
    }
}
