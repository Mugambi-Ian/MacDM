import Foundation
import MacDMModels
import Observation
import SwiftUI

/// The app's state, fed by the queue's event stream (spec/05 section 1).
@Observable @MainActor
final class AppModel {
    // MARK: Jobs

    private(set) var boxes: [Job.ID: RowBox] = [:]
    /// Every job in queue order.
    private(set) var order: [Job.ID] = []
    private(set) var summary = QueueSummary()
    /// Until all that runs or is queued is done. Read from the rows, which change together with
    /// the summary, so that it is never behind them.
    var timeLeft: Duration? { order.lazy.compactMap { self.boxes[$0]?.row }.timeLeftTogether }
    /// When the schedule next lets downloads run; nil while it does. Apart from `summary`, so that a
    /// waiting row is not redrawn with every speed.
    private(set) var downloadsResumeAt: Date?
    /// Ids per sidebar item, in queue order. Recomputed when membership changes, never on a progress tick.
    private(set) var membership: [SidebarItem: [Job.ID]] = [:]
    private(set) var badges: [SidebarItem: Int] = [:]
    /// Complete, but the file is no longer where it was saved. They are in the list of their own
    /// and in no other.
    private(set) var deleted: Set<Job.ID> = []
    @ObservationIgnored private var fileChecks: Task<Void, Never>?
    /// The rows the table shows.
    private(set) var visible: [RowBox] = []
    /// The same rows under the folders they are saved in. Empty while the table is a list.
    private(set) var tree: [FolderBox] = []
    private(set) var folders: [UUID: FolderBox] = [:]
    @ObservationIgnored private var treeKey: [String] = []
    /// The last 60 speed samples per running job, one a second.
    private(set) var speedHistory: [Job.ID: [Double]] = [:]
    /// The last half hour of every torrent that is active, both ways.
    private(set) var torrentSpeeds: [Job.ID: SpeedLog] = [:]

    // MARK: View state

    var sidebar: SidebarItem = .all {
        didSet {
            guard sidebar != oldValue else { return }
            defaults?.set(sidebar.rawValue, forKey: "sidebarSelection")
            // The menus must not act on downloads that a feed's items or a search have taken the place of.
            if !sidebar.showsDownloads {
                selection = []
                detailsID = nil
            }
            refreshVisible()
        }
    }
    var sort = TableSort.queueOrder {
        didSet {
            guard sort != oldValue else { return }
            defaults?.set(sort.rawValue, forKey: "tableSort")
            refreshVisible()
        }
    }
    /// One after the other, or under the folders they are saved in.
    var listStyle = ListStyle.list {
        didSet {
            guard listStyle != oldValue else { return }
            defaults?.set(listStyle.rawValue, forKey: "listStyle")
            refreshTree()
        }
    }
    /// Folders of the tree that the owner closed, by path.
    private(set) var collapsedFolders: Set<String> = [] {
        didSet { defaults?.set(Array(collapsedFolders.sorted().prefix(Self.maximumCollapsed)), forKey: "collapsedFolders") }
    }
    private static let maximumCollapsed = 1_000
    /// Folders that the owner made in the tree, by path. They are shown also while they are empty.
    private(set) var madeFolders: Set<String> = [] {
        didSet {
            guard madeFolders != oldValue else { return }
            defaults?.set(Array(madeFolders.sorted().prefix(Self.maximumCollapsed)), forKey: "madeFolders")
            refreshTree()
        }
    }
    /// Column order, widths, and visibility. One copy, shared by the table and the View menu.
    var columns = TableColumnCustomization<ListEntry>() {
        didSet {
            if let data = try? JSONEncoder().encode(columns) { defaults?.set(data, forKey: TableColumnID.storageKey) }
        }
    }
    var searchText = "" {
        didSet { if searchText != oldValue { refreshVisible() } }
    }
    /// The downloads that commands act on: those selected, and those in a selected folder.
    var selection: Set<Job.ID> = [] {
        didSet {
            guard selection != oldValue else { return }
            refreshSelectionItems()
            if jobIDs(in: tableSelection) != selection { tableSelection = selection }
        }
    }
    /// The rows selected in the table. In the tree a folder can be one of them.
    var tableSelection: Set<UUID> = [] {
        didSet {
            guard tableSelection != oldValue else { return }
            let jobs = jobIDs(in: tableSelection)
            if jobs != selection { selection = jobs }
        }
    }
    private(set) var selectionItems: [ActionItem] = []
    var isSearchPresented = false
    var isTableFocused = false
    var settings: Settings {
        didSet { if settings != oldValue { live?.settingsChanged(settings) } }
    }

    // MARK: Presentation

    var addRequest: AddRequest? {
        didSet { if addRequest == nil, oldValue != nil { showNextOffer(after: Self.offerGap) } }
    }
    /// The question that is on the screen, and those that wait for it to be answered.
    var linkOffer: LinkOffer?
    @ObservationIgnored var waitingOffers: [LinkOffer] = []
    /// The archive whose "Stop" waits for the owner's answer.
    var extractionToStop: Job.ID?
    /// "Extract" on archives, running or waiting their turn.
    @ObservationIgnored var extractions: [Job.ID: Task<Void, Never>] = [:]
    var detailsID: Job.ID?
    var detailsAnchoredToRow = true
    var quickLookURL: URL?
    var quickLookURLs: [URL] = []
    var removal: Removal?
    var fileRemoval: Removal?
    var prompt: Prompt?
    /// The "Create Torrent…" sheet.
    var creation: CreateTorrentForm?
    /// Torrent files that could not be added from the watch folder, the newest first.
    var watchFolderProblems: [WatchFolderNotice] = []
    @ObservationIgnored var optionChanges: Task<Void, Never>?
    @ObservationIgnored private var watching: Task<Void, Never>?
    var alert: AppAlert?
    /// What a check for a new version found (spec/05 section 16).
    var updateNotice: UpdateNotice?
    var isChoosingTorrent = false
    /// Opens or fronts the torrent inspector window.
    @ObservationIgnored var openInspector: (() -> Void)?
    var importSession: ManagerImportSession? {
        didSet { if let oldValue, oldValue !== importSession { tidyUp { await oldValue.stop() } } }
    }
    /// The "Import from Browser…" sheet.
    var browserImport: BrowserImportSession? {
        didSet { if let oldValue, oldValue !== browserImport { tidyUp { await oldValue.stop() } } }
    }
    /// Imports whose sheet has gone while they were still taking back what they had made. Quitting waits
    /// for them.
    @ObservationIgnored private var tidying: Task<Void, Never>?
    var welcome: WelcomeModel?

    /// Menu bar, Dock, clipboard, notifications, login item. nil in tests that don't need them.
    private(set) var desktop: DesktopServices?

    func installDesktop(_ dependencies: DesktopDependencies) {
        desktop = DesktopServices(model: self, dependencies: dependencies)
    }

    /// nil without the real queue.
    private(set) var feeds: FeedsModel?
    /// nil without the real queue.
    private(set) var search: SearchModel?
    private(set) var searchSettings: SearchSettingsModel?
    /// The browser connection, the feeds, and what follows the queue.
    @ObservationIgnored private(set) var live: LiveServices?

    /// Call once `start()` has returned.
    func startServices(hub: CaptureHub) async {
        guard isReady, live == nil, let stack = services.stack else {
            if feeds == nil, !sidebar.showsDownloads { sidebar = .all }
            return
        }
        let live = LiveServices(model: self, stack: stack, hub: hub)
        self.live = live
        feeds = live.feeds
        search = live.search
        searchSettings = live.searchSettings
        await live.start(settings)
    }

    /// Keeps the copy shown here in step, and leaves a feed that is no longer there.
    func feedsDidChange(_ feeds: [Feed]) {
        if settings.feeds != feeds { settings.feeds = feeds }
        if let shown = sidebar.feedID, !feeds.contains(where: { $0.id == shown }) { sidebar = .all }
    }

    /// The list and settings are loaded.
    private(set) var isReady = false

    @ObservationIgnored var didOfferWelcome = false
    /// The last settings change on its way to the store. Quitting waits for it.
    @ObservationIgnored var settingsSave: Task<Void, Never>?
    @ObservationIgnored var settingsChanges = 0
    @ObservationIgnored lazy var support = SupportServices.make(for: services)

    @ObservationIgnored var visibleRowIDs: Set<Job.ID> = []
    @ObservationIgnored weak var undoManager: UndoManager?

    // MARK: Plumbing

    @ObservationIgnored let services: AppServices
    var queue: any QueueFacade { services.queue }
    @ObservationIgnored let system: any SystemActing
    @ObservationIgnored private let defaults: UserDefaults?
    @ObservationIgnored private let now: () -> ContinuousClock.Instant
    @ObservationIgnored private var eventTask: Task<Void, Never>?
    @ObservationIgnored private var rebuildScheduled = false
    @ObservationIgnored private var changes = 0
    @ObservationIgnored private var resortScheduled = false
    @ObservationIgnored private var flushScheduled = false
    @ObservationIgnored private var lastApplied: [Job.ID: ContinuousClock.Instant] = [:]
    @ObservationIgnored private var lastSample: [Job.ID: ContinuousClock.Instant] = [:]
    @ObservationIgnored private var pending: [Job.ID: JobProgress] = [:]

    static let progressInterval = Duration.milliseconds(250)

    /// `defaults: nil` keeps view state in memory, for tests.
    init(services: AppServices = QueueFactory.make(), defaults: UserDefaults? = .standard,
         system: any SystemActing = WorkspaceActions(),
         now: @escaping () -> ContinuousClock.Instant = { ContinuousClock().now }) {
        self.services = services
        self.defaults = defaults
        self.system = system
        self.now = now
        settings = services.initialSettings
        defer {
            services.prompts?.present = { [weak self] name, folder in
                guard let window = await self?.desktop?.windowForSheet() else { return .keepBoth }
                return await DuplicateAlert.ask(name: name, folder: folder, on: window)
            }
        }
        sidebar = defaults?.string(forKey: "sidebarSelection").flatMap(SidebarItem.init(rawValue:)) ?? .all
        sort = TableSort(rawValue: defaults?.string(forKey: "tableSort") ?? "")
        if let data = defaults?.data(forKey: TableColumnID.storageKey),
           let stored = try? JSONDecoder().decode(TableColumnCustomization<ListEntry>.self, from: data) {
            columns = stored
        }
        collapsedFolders = Set(defaults?.stringArray(forKey: "collapsedFolders") ?? [])
        madeFolders = Set(defaults?.stringArray(forKey: "madeFolders") ?? [])
        // The tree is what a new installation shows (owner, 2026-12-27). A model with nowhere to keep
        // the choice, as in the tests and the previews, has the plain list.
        listStyle = defaults.map { $0.string(forKey: "listStyle").flatMap(ListStyle.init(rawValue:)) ?? .tree } ?? .list
    }

    func start() async {
        guard eventTask == nil else { return }
        if let loaded = try? await services.settings.load() { settings = loaded }
        desktop?.settingsChanged()
        let stream = await queue.events()
        eventTask = Task { [weak self] in
            for await event in stream {
                guard let self else { return }
                self.handle(event)
            }
        }
        // Before the queue starts: a folder that is missing is reported once.
        let problems = await queue.watchFolderProblems()
        watching = Task { [weak self] in for await problem in problems { self?.watchFolderFailed(problem) } }
        do {
            try await queue.start()
        } catch {
            alert = AppAlert(title: String(localized: "The download list could not be loaded"),
                             detail: error.localizedDescription + " " + String(localized: "Quit MacDM, then open it again."))
            return
        }
        // Damaged settings were replaced while the queue started.
        if let loaded = try? await services.settings.load(), loaded != settings {
            settings = loaded
            desktop?.settingsChanged()
        }
        let notices = await queue.takeLaunchNotices()
        if let told = AppAlert(notices) { alert = told }
        // The list is loaded: what a crash left of an import that it does not have is taken back.
        await support.otherApps.recover()
        isReady = true
        fileChecks = Task { [weak self] in
            while !Task.isCancelled {
                await self?.checkFiles()
                try? await Task.sleep(for: Self.fileCheckInterval)
            }
        }
    }

    static let fileCheckInterval = Duration.seconds(30)

    /// Looks whether the files of the completed downloads are still there. One that was extracted
    /// and then removed by MacDM is not deleted while what came out of it is there.
    func checkFiles() async {
        var places: [Job.ID: [String]] = [:]
        for box in boxes.values where box.row.job.status == .completed {
            guard let path = box.row.job.finalPath else { continue }
            places[box.id] = [path] + (box.row.job.extraction?.folder.map { [$0] } ?? [])
        }
        let missing = await system.missing(Array(Set(places.values.joined()).union(madeFolders)))
        forgetFolders(missing)
        // What changed while the disk was read is left for the next time.
        let gone = Set(places.filter { id, paths in
            paths.allSatisfy(missing.contains) && boxes[id]?.row.job.status == .completed && boxes[id]?.row.job.finalPath == paths[0]
        }.keys)
        guard gone != deleted else { return }
        deleted = gone
        for box in boxes.values where box.row.isDeleted != gone.contains(box.id) { box.row.isDeleted = gone.contains(box.id) }
        rebuild()
    }

    private func tidyUp(_ work: @escaping @MainActor () async -> Void) {
        let before = tidying
        tidying = Task {
            await before?.value
            await work()
        }
    }

    /// Checkpoints and stops the downloads, writes everything to disk, and posts the notifications
    /// that were being held back to be combined.
    func shutDown() async {
        fileChecks?.cancel()
        desktop?.stop()
        // First, so that a browser is not told of a download that the queue no longer takes.
        await live?.stop()
        await importSession?.stop()
        await browserImport?.stop()
        await tidying?.value
        await welcome?.managers.stop()
        await welcome?.browsers.stop()
        await settingsSave?.value
        await queue.shutDown()
        // The queue ends the stream, after its last changes.
        await eventTask?.value
        watching?.cancel()
        desktop?.notifications.flush()
        await desktop?.notifications.settle()
    }

    /// After `shutDown`: what to tell the owner when the list or the settings are not on the disk.
    func saveBeforeQuitting() async -> String? {
        do {
            try await queue.save()
            return nil
        } catch {
            let isFull = [.ENOSPC, .EDQUOT].contains((error as? POSIXError)?.code)
            return isFull
                ? String(localized: "The disk is full. Free some space, then try again. If you quit now, the latest changes to your downloads are lost.")
                : String(localized: "\(error.localizedDescription) If you quit now, the latest changes to your downloads are lost.")
        }
    }

    // MARK: Events

    func handle(_ event: QueueEvent) {
        switch event {
        case .jobChanged(let job): apply(job)
        case .jobRemoved(let id): drop(id)
        case .progress(let progress): receive(progress)
        case .activity(let id, let activity):
            // A torrent reports every second; a row that has nothing new is not redrawn.
            if let box = boxes[id], box.row.activity != activity { box.row.activity = activity }
            if let torrent = activity.torrent, let row = boxes[id]?.row {
                torrentSpeeds[id, default: SpeedLog()].add(
                    down: row.speed ?? 0, up: torrent.uploadBytesPerSecond, at: now())
            }
            if activity.torrent != nil, sort.column?.isVolatile == true { scheduleResort() }
        case .summary(let new):
            // The queue sends a summary after the progress it counts: the rows change with it.
            applyPending()
            if new != summary {
                summary = new
                let resumes = new.nextScheduleChange.flatMap { $0.resumes ? $0.date : nil }
                if resumes != downloadsResumeAt { downloadsResumeAt = resumes }
                desktop?.summaryChanged()
            }
        }
    }

    private func apply(_ job: Job) {
        desktop?.jobChanged(from: boxes[job.id]?.row.job, to: job)
        guard let box = boxes[job.id] else {
            boxes[job.id] = RowBox(JobRow(job: job))
            setNeedsRebuild()
            return
        }
        let old = box.row.job
        box.row.job = job
        // Downloaded again, or its file is somewhere else now: looked at afresh.
        if deleted.contains(job.id), job.status != .completed || job.finalPath != old.finalPath {
            deleted.remove(job.id)
            box.row.isDeleted = false
            setNeedsRebuild()
        }
        if job.status != .running {
            box.row.progress = nil
            pending[job.id] = nil
            lastApplied[job.id] = nil
            speedHistory[job.id] = nil
        }
        if job.status != .waiting && job.status != .processing {
            // A torrent's numbers stay while it goes on downloading or seeding.
            let goesOn = old.status == job.status && (job.status == .running || job.status == .completed)
            let activity = JobActivity(torrent: goesOn ? box.row.activity.torrent : nil)
            if box.row.activity != activity { box.row.activity = activity }
        }
        let membershipChanged = old.status != job.status || old.category != job.category
            || old.priority != job.priority || old.queueIndex != job.queueIndex || old.isSeeding != job.isSeeding
        // Anything the search or the sort reads.
        let orderChanged = old.name != job.name || old.sources != job.sources || old.totalBytes != job.totalBytes
            || old.destinationDirectory != job.destinationDirectory || old.finalPath != job.finalPath
        if membershipChanged || orderChanged { setNeedsRebuild() }
        if selection.contains(job.id), ActionItem(old) != ActionItem(job) { refreshSelectionItems() }
    }

    private func drop(_ id: Job.ID) {
        desktop?.jobRemoved(id)
        boxes[id] = nil
        deleted.remove(id)
        pending[id] = nil
        lastApplied[id] = nil
        lastSample[id] = nil
        speedHistory[id] = nil
        torrentSpeeds[id] = nil
        if detailsID == id { detailsID = nil }
        setNeedsRebuild()
    }

    /// Waits for the summary that counts it, at most four times a second, so that the rows and the
    /// status bar never disagree. Without one it is shown after 250 ms.
    private func receive(_ progress: JobProgress) {
        guard boxes[progress.jobID] != nil else { return }
        pending[progress.jobID] = progress
        scheduleFlush()
    }

    private func applyPending() {
        let instant = now()
        for progress in pending.values { apply(progress, at: instant) }
    }

    private func apply(_ progress: JobProgress, at instant: ContinuousClock.Instant) {
        let id = progress.jobID
        guard let box = boxes[id], box.row.job.status == .running else { return }
        pending[id] = nil
        lastApplied[id] = instant
        box.row.progress = progress
        if lastSample[id].map({ instant - $0 >= .seconds(1) }) ?? true {
            lastSample[id] = instant
            speedHistory[id] = Array(((speedHistory[id] ?? []) + [progress.bytesPerSecond]).suffix(60))
        }
        if sort.column?.isVolatile == true { scheduleResort() }
    }

    func flushPending() {
        let instant = now()
        for (id, progress) in pending where lastApplied[id].map({ instant - $0 >= Self.progressInterval }) ?? true {
            apply(progress, at: instant)
        }
        if !pending.isEmpty { scheduleFlush() }
    }

    private func scheduleFlush() {
        guard !flushScheduled else { return }
        flushScheduled = true
        Task { [weak self] in
            try? await Task.sleep(for: Self.progressInterval)
            self?.flushScheduled = false
            self?.flushPending()
        }
    }

    // MARK: Derived collections

    /// Waits for a burst of changes to settle, so that loading a long list updates the table once,
    /// but never longer than half a second.
    private func setNeedsRebuild() {
        changes += 1
        guard !rebuildScheduled else { return }
        rebuildScheduled = true
        Task { [weak self] in
            var seen = 0
            for _ in 0..<16 {
                guard let self, seen != self.changes else { break }
                seen = self.changes
                try? await Task.sleep(for: .milliseconds(30))
            }
            self?.rebuild()
        }
    }

    private func scheduleResort() {
        guard !resortScheduled else { return }
        resortScheduled = true
        Task { [weak self] in
            try? await Task.sleep(for: .seconds(1))
            self?.resortScheduled = false
            self?.refreshVisible()
        }
    }

    /// Recomputes the cached collections now.
    func rebuild() {
        rebuildScheduled = false
        let jobs = boxes.values.map(\.row.job).sorted(by: TableSort.startsBefore)
        order = jobs.map(\.id)
        var members: [SidebarItem: [Job.ID]] = [:]
        var counts: [SidebarItem: Int] = [:]
        for job in jobs {
            if deleted.contains(job.id) {
                members[.deleted, default: []].append(job.id)
                continue
            }
            for item in SidebarItem.filters where item.contains(job) { members[item, default: []].append(job.id) }
            members[.category(job.category), default: []].append(job.id)
            if job.status != .completed { counts[.category(job.category), default: 0] += 1 }
        }
        for item in [SidebarItem.all, .active, .queued, .failed, .seeding, .torrentsDownloading, .torrentsPaused, .torrentsFailed] { counts[item] = members[item]?.count ?? 0 }
        membership = members
        badges = counts
        refreshVisible()
        selection.formIntersection(boxes.keys)
        refreshSelectionItems()
    }

    private func refreshVisible() {
        var rows = (membership[sidebar] ?? []).compactMap { boxes[$0] }
        let query = searchText.trimmingCharacters(in: .whitespaces)
        if !query.isEmpty { rows = rows.filter { JobSearch.matches($0.row.job, query) } }
        if sort.column != nil { rows.sort { sort.areInOrder($0.row, $1.row) } }
        if rows.map(\.id) != visible.map(\.id) { visible = rows }
        refreshTree()
    }

    /// Builds the folders again when a download came, went, or is saved somewhere else.
    private func refreshTree() {
        guard listStyle == .tree else {
            if !tree.isEmpty || !folders.isEmpty {
                (tree, folders, treeKey) = ([], [:], [])
                settleSelection()
            }
            return
        }
        let items = visible.map { (id: $0.id, directory: FolderTree.directory(of: $0.row.job)) }
        // A search is for downloads; a feed or a search for torrents shows none.
        let isSearching = !searchText.trimmingCharacters(in: .whitespaces).isEmpty
        let made = (sidebar == .all || !items.isEmpty) && sidebar.showsDownloads && !isSearching ? madeFolders.sorted() : []
        let key = items.map { "\($0.id) \($0.directory)" } + made
        guard key != treeKey || (tree.isEmpty && !key.isEmpty) else { return }
        treeKey = key
        tree = FolderTree.build(items, made: made).map { FolderBox($0, boxes: boxes) }
        folders = Dictionary(tree.flatMap(\.withFolders).map { ($0.id, $0) }) { first, _ in first }
        settleSelection()
    }

    /// A folder that is gone is no longer selected, and a selected folder stands for what is in it now.
    private func settleSelection() {
        let kept = tableSelection.filter { boxes[$0] != nil || folders[$0] != nil }
        if kept != tableSelection { tableSelection = kept }
        let jobs = jobIDs(in: tableSelection)
        if jobs != selection { selection = jobs }
    }

    /// The downloads among the rows, with those of the folders among them.
    func jobIDs(in rows: Set<UUID>) -> Set<Job.ID> {
        guard !folders.isEmpty else { return rows }
        var jobs: Set<Job.ID> = []
        for id in rows {
            if let folder = folders[id] { jobs.formUnion(folder.all.map(\.id)) } else { jobs.insert(id) }
        }
        return jobs
    }

    func isExpanded(_ folder: FolderBox) -> Bool { !collapsedFolders.contains(folder.path) }

    func setExpanded(_ isExpanded: Bool, _ folder: FolderBox) {
        if isExpanded { collapsedFolders.remove(folder.path) } else { collapsedFolders.insert(folder.path) }
    }

    func expandAll() { collapsedFolders = [] }

    /// The owner made this folder: it is a row of the tree from now on, and open.
    func noteFolder(_ path: String) {
        openFolder(path)
        madeFolders.insert(path)
    }

    func openFolder(_ path: String) { collapsedFolders.remove(path) }

    /// A folder has another name: what the tree remembers about it, and about those in it, follows.
    func folderRenamed(from old: String, to new: String) {
        func moved(_ paths: Set<String>) -> Set<String> { Set(paths.map { FolderPath.moved($0, from: old, to: new) ?? $0 }) }
        collapsedFolders = moved(collapsedFolders)
        madeFolders = moved(madeFolders)
    }

    /// Folders that were made here and are gone from the disk are no rows any more.
    func forgetFolders(_ missing: Set<String>) {
        madeFolders.subtract(missing)
    }

    func collapseAll() { collapsedFolders.formUnion(folders.values.map(\.path)) }

    /// Double-click and Return in the table: a folder opens or closes, a download is opened.
    func activateRows(_ rows: Set<UUID>) {
        let chosen = rows.compactMap { folders[$0] }
        if !chosen.isEmpty, chosen.count == rows.count {
            let opens = chosen.contains { !isExpanded($0) }
            for folder in chosen { setExpanded(opens, folder) }
        } else {
            activate(rows.filter { boxes[$0] != nil })
        }
    }

    private func refreshSelectionItems() {
        let items = items(for: selection)
        if items != selectionItems { selectionItems = items }
    }

    func items(for ids: Set<Job.ID>) -> [ActionItem] {
        orderedIDs(ids).compactMap { boxes[$0].map { ActionItem($0.row.job) } }
    }

    /// The given ids in queue order.
    func orderedIDs(_ ids: Set<Job.ID>) -> [Job.ID] {
        ids.count == 1 ? Array(ids) : order.filter(ids.contains)
    }

    func jobs(_ ids: [Job.ID]) -> [Job] {
        ids.compactMap { id in
            boxes[id].map { box in
                var job = box.row.job
                job.receivedBytes = box.row.received
                return job
            }
        }
    }
}
