import AppKit
import MacDMModels
import Observation

/// Whether this run may touch the pasteboard, notifications, and login items.
enum SystemHooks {
    static let variable = "MACDM_DISABLE_SYSTEM_HOOKS"

    /// Off when asked for, and in an app hosting tests.
    static func isDisabled(_ environment: [String: String] = ProcessInfo.processInfo.environment) -> Bool {
        environment[variable] == "1" || environment["XCTestConfigurationFilePath"] != nil
    }
}

/// The system objects behind the menu bar, Dock, clipboard, notifications, and login item.
@MainActor
struct DesktopDependencies {
    var pasteboard: any PasteboardReading
    var notifications: any NotificationCentre
    var dockTile: any DockTileShowing
    var loginItem: any LoginItemControlling
    var clock = DesktopClock()
    var releases: any ReleaseFetching = InertReleases()
    var updateMemory = UpdateMemory.inMemory()
    var version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "0"

    static func make(environment: [String: String] = ProcessInfo.processInfo.environment) -> DesktopDependencies {
        let off = SystemHooks.isDisabled(environment)
        return DesktopDependencies(
            pasteboard: off ? InertPasteboard() : SystemPasteboard(),
            notifications: off ? InertNotificationCentre() : SystemNotificationCentre(),
            dockTile: SystemDockTile(),
            loginItem: off ? InertLoginItem() : SystemLoginItem(),
            releases: off ? InertReleases() : GitHubReleases(),
            updateMemory: off ? .inMemory() : .stored(in: .standard))
    }
}

/// Everything the app does outside its windows (spec/06). Fed by `AppModel`.
@Observable @MainActor
final class DesktopServices {
    private(set) var offer: ClipboardWatcher.Pending?
    private(set) var menuBar = MenuBarState()
    private(set) var loginItemMessage: String?
    private(set) var notificationsDenied = false

    @ObservationIgnored let watcher: ClipboardWatcher
    @ObservationIgnored let notifications: NotificationService
    @ObservationIgnored let updates: UpdateChecker
    @ObservationIgnored private weak var model: AppModel?
    @ObservationIgnored private let loginItem: any LoginItemControlling
    @ObservationIgnored private var labelThrottle: Throttle<MenuBarState>?
    @ObservationIgnored private var dockThrottle: Throttle<DockState>?

    // MARK: Windows

    /// Opens the main window; set by whichever view can.
    @ObservationIgnored var openWindow: (() -> Void)?
    @ObservationIgnored var activate: () -> Void = { NSApplication.shared.activate() }
    @ObservationIgnored var mainWindowIsKey: () -> Bool = { false }
    @ObservationIgnored private weak var mainWindow: NSWindow?
    @ObservationIgnored private var keyObserver: (any NSObjectProtocol)?
    @ObservationIgnored private var suppressesWindow = false
    @ObservationIgnored private(set) var mainWindowWasShown = false

    // MARK: Queue state

    @ObservationIgnored private var failedSinceFront = false
    @ObservationIgnored private var busy: Set<Job.ID> = []
    @ObservationIgnored private var finished: [Job.ID: Job] = [:]
    /// Called by the after-all countdown's Cancel button (WP23).
    @ObservationIgnored var cancelSleep: () -> Void = {}

    init(model: AppModel, dependencies: DesktopDependencies) {
        self.model = model
        updates = UpdateChecker(
            releases: dependencies.releases, clock: dependencies.clock, memory: dependencies.updateMemory,
            current: dependencies.version,
            isOn: { [weak model] in model?.settings.checkForUpdates == true },
            present: { [weak model] in model?.updateNotice = $0 })
        loginItem = dependencies.loginItem
        let clock = dependencies.clock
        let tile = dependencies.dockTile
        watcher = ClipboardWatcher(
            pasteboard: dependencies.pasteboard, clock: clock,
            settings: { [weak model] in model?.settings ?? Settings() },
            existing: { [weak model] in
                // A torrent is known by its hash, however it was added.
                Set(model?.boxes.values.map(\.row.job).flatMap { job in
                    [job.primaryURL, job.torrent.flatMap { TorrentLink.plainMagnet($0) }].compactMap(\.self)
                } ?? [])
            })
        notifications = NotificationService(
            centre: dependencies.notifications, clock: clock,
            settings: { [weak model] in model?.settings ?? Settings() })
        notifications.mainWindowIsKey = { [weak self] in self?.mainWindowIsKey() ?? false }
        labelThrottle = Throttle(clock: clock) { [weak self] in self?.menuBar = $0 }
        dockThrottle = Throttle(clock: clock) { tile.show($0) }
        mainWindowIsKey = { [weak self] in
            guard let window = self?.mainWindow, NSApplication.shared.isActive,
                  let key = NSApplication.shared.keyWindow else { return false }
            return key === window || key.sheetParent === window
        }
        watcher.onChange = { [weak self] in self?.offerChanged($0) }
        watcher.onAutoAdd = { [weak self] urls in Task { await self?.addCopied(urls, announce: true) } }
        (dependencies.notifications as? SystemNotificationCentre)?.onResponse = { [weak self] in
            await self?.respond($0)
        }
    }

    func start() {
        settingsChanged()
        watcher.start()
        updates.start()
    }

    /// The app is quitting: nothing new is looked for.
    func stop() {
        watcher.stop()
        updates.stop()
    }

    // MARK: From the model

    static func isBusy(_ status: JobStatus) -> Bool {
        [.queued, .running, .waiting, .processing].contains(status)
    }

    /// `old` is nil the first time a job is seen, which is never news.
    func jobChanged(from old: Job?, to job: Job) {
        if Self.isBusy(job.status) {
            busy.insert(job.id)
            finished[job.id] = nil
        }
        guard let old, old.status != job.status else { return }
        if job.status == .completed {
            finished[job.id] = job
            notifications.jobCompleted(job)
        } else if job.status == .failed {
            notifications.jobFailed(job)
            if !mainWindowIsKey() {
                failedSinceFront = true
                updateLabel()
            }
        }
        if !Self.isBusy(job.status), busy.remove(job.id) != nil, busy.isEmpty {
            // Only an end counts: pausing the last one finishes nothing.
            if (job.status == .completed || job.status == .failed), !finished.isEmpty {
                notifications.queueEmptied(count: finished.count,
                                           bytes: NotificationService.bytes(Array(finished.values)))
            }
            finished = [:]
        }
    }

    func jobRemoved(_ id: Job.ID) {
        busy.remove(id)
        finished[id] = nil
    }

    func summaryChanged() {
        updateLabel()
        if let summary = model?.summary { dockThrottle?.submit(DockState.make(summary)) }
    }

    func settingsChanged() {
        updateLabel()
    }

    /// "Check for Updates…": the owner is told the outcome whatever it is.
    func checkForUpdates() {
        Task { await updates.check(manual: true) }
    }

    /// The toggle in Settings. Turned on, it looks now if it has not today.
    func setChecksForUpdates(_ on: Bool) {
        model?.updateSettings { $0.checkForUpdates = on }
        if on { Task { await updates.checkIfDue() } }
    }

    func didWritePasteboard() {
        watcher.noteOwnWrite()
    }

    private func updateLabel() {
        guard let model else { return }
        labelThrottle?.submit(.make(summary: model.summary, showSpeed: model.settings.showSpeedInMenuBar,
                                    failed: failedSinceFront))
    }

    // MARK: Main window

    func showMainWindow() {
        suppressesWindow = false
        openWindow?()
        activate()
    }

    /// The main window, opened if need be, to show a question on. nil if it does not appear.
    func windowForSheet() async -> NSWindow? {
        if mainWindow?.isVisible != true { showMainWindow() }
        for _ in 0..<60 where mainWindow?.isVisible != true {
            try? await Task.sleep(for: .milliseconds(50))
        }
        NSApplication.shared.requestUserAttention(.informationalRequest)
        return mainWindow?.isVisible == true ? mainWindow : nil
    }

    /// A login launch opens no window (spec/06 section 5). The window may come before or after
    /// this call, and the wish lapses so that it can't swallow one the owner asks for later.
    func suppressMainWindow(for time: Duration = .seconds(3)) {
        suppressesWindow = true
        mainWindowWasShown = false
        mainWindow?.close()
        Task { [weak self] in
            try? await Task.sleep(for: time)
            self?.suppressesWindow = false
        }
    }

    func allowMainWindow() { suppressesWindow = false }

    func attach(_ window: NSWindow) {
        if suppressesWindow {
            suppressesWindow = false
            Task { window.close() }
        } else {
            mainWindowWasShown = true
        }
        guard window !== mainWindow else { return }
        mainWindow = window
        keyObserver.map(NotificationCenter.default.removeObserver)
        keyObserver = NotificationCenter.default.addObserver(
            forName: NSWindow.didBecomeKeyNotification, object: window, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.mainWindowBecameKey() }
        }
    }

    func mainWindowBecameKey() {
        mainWindowWasShown = true
        guard failedSinceFront else { return }
        failedSinceFront = false
        updateLabel()
    }

    // MARK: Clipboard offers

    private func offerChanged(_ new: ClipboardWatcher.Pending?) {
        offer = new
        if let new {
            notifications.offer(new)
        } else {
            notifications.clearOffer()
        }
    }

    /// "Download": `id` is nil when the button shows the current offer.
    func acceptOffer(_ id: UUID? = nil) async {
        guard let pending = watcher.take(id) else { return }
        await addCopied(pending.urls, announce: false)
    }

    func dismissOffer(_ id: UUID? = nil) {
        _ = watcher.take(id)
    }

    private func addCopied(_ urls: [URL], announce: Bool) async {
        guard let model else { return }
        let outcomes = await model.queue.submit(urls.map { JobDraft(url: $0, origin: .clipboard) })
        var existing: Set<Job.ID> = []
        var refusal: String?
        for (url, outcome) in zip(urls, outcomes) {
            switch outcome {
            case .added(let id):
                if announce { notifications.addedFromClipboard(ClipboardWatcher.displayName(url), jobID: id) }
            case .duplicate(let id), .duplicateCompleted(let id): existing.insert(id)
            case .rejected(let error): refusal = error.message
            }
        }
        // Nobody asked for an automatic add, so it does not open windows.
        guard !announce else { return }
        if let refusal {
            model.alert = AppAlert(title: String(localized: "The copied link could not be added"),
                                   detail: refusal + " " + String(localized: "Check the link, then copy it again."))
            showMainWindow()
        } else if !existing.isEmpty {
            model.show(existing)
            showMainWindow()
        }
    }

    // MARK: Notifications

    /// Works with the main window closed: nothing here needs a view.
    func respond(_ response: NotificationResponse) async {
        guard let model else { return }
        let file = response.path.map { URL(filePath: $0) }
        switch response.action {
        case .showInFinder: file.map { model.system.reveal([$0]) }
        case .open: file.map { model.system.open($0) }
        case .retry:
            if let id = response.jobID, await wait(for: id) { model.perform(.retry, on: [id]) }
        case .download: await acceptOffer(response.offerID)
        case .ignore: dismissOffer(response.offerID)
        case .cancel: cancelSleep()
        case .showInApp, nil:
            // A click on the body of an offer opens the window, where the banner waits.
            showMainWindow()
            if let id = response.jobID, await wait(for: id) { model.show([id]) }
        }
    }

    /// A click can be what launched the app, before the list is in.
    private func wait(for id: Job.ID) async -> Bool {
        for _ in 0..<40 {
            if model?.order.contains(id) == true { return true }
            try? await Task.sleep(for: .milliseconds(50))
        }
        return model?.boxes[id] != nil
    }

    func refreshNotificationAuthorization() async {
        notificationsDenied = await notifications.authorization() == .denied
    }

    static let notificationSettingsURL = URL(string: "x-apple.systempreferences:com.apple.Notifications-Settings.extension")

    // MARK: Login item

    func setLaunchAtLogin(_ on: Bool) {
        loginItemMessage = nil
        do {
            if on {
                try loginItem.register()
                if loginItem.status == .requiresApproval {
                    loginItemMessage = String(localized: "Allow MacDM in System Settings > General > Login Items.")
                }
            } else {
                try loginItem.unregister()
            }
            model?.updateSettings { $0.launchAtLogin = on }
        } catch {
            loginItemMessage = error.localizedDescription
            let stays = !on && loginItem.status == .enabled
            model?.updateSettings { $0.launchAtLogin = stays }
        }
    }

    /// The owner can remove the item in System Settings; the toggle follows.
    func syncLoginItem() {
        guard model?.settings.launchAtLogin == true,
              loginItem.status == .notRegistered || loginItem.status == .notFound else { return }
        model?.updateSettings { $0.launchAtLogin = false }
    }

    // MARK: Dock menu

    func dockMenu() -> NSMenu {
        DockMenu.menu(DockMenu.items(activeNames: activeNames)) { [weak self] in self?.perform($0) }
    }

    /// In queue order.
    private var activeNames: [String] {
        guard let model else { return [] }
        let jobs: [Job] = model.order.compactMap { model.boxes[$0]?.row.job }
        return jobs.filter { $0.status == .running || $0.status == .processing }.map(\.name)
    }

    func perform(_ command: DockMenu.Command) {
        guard let model else { return }
        switch command {
        case .newDownload:
            showMainWindow()
            model.showAddSheet()
        case .addFromClipboard:
            showMainWindow()
            model.addFromClipboard()
        case .pauseAll: model.pauseAll()
        case .resumeAll: model.resumeAll()
        }
    }
}
