import AppKit
import MacDMModels

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    static var model: AppModel?
    private var handoff: HandoffReceiver?
    private var sheetObserver: (any NSObjectProtocol)?
    static let quitPatience = Duration.seconds(20)

    func applicationDidFinishLaunching(_ notification: Notification) {
        guard let model = Self.model else { return }
        NSApp.servicesProvider = ServiceProvider.shared
        sheetObserver = Self.letSheetsBeQuit()
        if LoginLaunch.isLoginItem(NSAppleEventManager.shared().currentAppleEvent) {
            model.desktop?.suppressMainWindow()
        }
        if let stack = model.services.stack {
            handoff = HandoffReceiver(paths: stack.paths) { [weak self] in self?.receive($0) }
            handoff?.start()
        }
        // Refreshes the unpacked extension folder; a failure is retried from Settings.
        let extensionInstaller = ExtensionInstaller.bundled(into: model.support.paths)
        Task.detached { _ = try? extensionInstaller?.installIfNewer() }
        Task {
            await model.start()
            model.desktop?.start()
            CaptureHub.shared.modelDidStart(model)
            await model.startServices(hub: .shared)
            #if DEBUG
            await Self.loadLaunchSample(model)
            #endif
        }
    }

    /// By default a window with a sheet keeps the app from quitting, and with it the Mac from shutting
    /// down. A browser can open the Add sheet while nobody is there.
    static func letSheetsBeQuit(_ centre: NotificationCenter = .default) -> any NSObjectProtocol {
        centre.addObserver(forName: NSWindow.willBeginSheetNotification, object: nil, queue: .main) { note in
            nonisolated(unsafe) let object = note.object
            MainActor.assumeIsolated {
                guard let window = object as? NSWindow else { return }
                // The sheet is attached once this notification has been delivered.
                Task { for sheet in window.sheets { sheet.preventsApplicationTerminationWhenModal = false } }
            }
        }
    }

    #if DEBUG
    /// `-MacDMSampleData demo` or `-MacDMSampleData 5000`.
    private static func loadLaunchSample(_ model: AppModel) async {
        guard let value = QueueFactory.sampleData, let sample = model.services.sample
        else { return }
        if value == "demo" {
            let writes = ProcessInfo.processInfo.environment[AppPaths.dataDirectoryVariable] != nil
            await sample.insert(SampleData.demo(directory: model.settings.downloadDirectory, writeFiles: writes))
        } else if let count = Int(value) {
            model.loadSampleData(min(count, 20_000))
        }
    }
    #endif

    /// Dock drops and "Open With": links, link files, and `.torrent` files; and links of the schemes
    /// `macdm:` and `magnet:`, which any web page can open.
    func application(_ application: NSApplication, open urls: [URL]) { open(urls) }

    func applicationDidBecomeActive(_ notification: Notification) { handoff?.look() }

    /// From a second copy, which has ended. Opened with nothing, it wanted the window.
    private func receive(_ urls: [URL]) {
        if urls.isEmpty {
            Self.model?.desktop?.showMainWindow()
        } else {
            open(urls)
            // A file brings no window with it.
            if urls.contains(where: { $0.scheme?.lowercased() != MacDMLink.scheme }) { Self.model?.desktop?.showMainWindow() }
        }
    }

    private func open(_ urls: [URL]) {
        CaptureHub.shared.open(urls)
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        guard let model = Self.model, model.settings.showMenuBarItem else { return true }
        // After a login launch there has been no window to close yet.
        if model.desktop?.mainWindowWasShown == false { return false }
        return !model.settings.keepRunningWhenWindowCloses
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows: Bool) -> Bool {
        // SwiftUI reopens the single window.
        Self.model?.desktop?.allowMainWindow()
        return true
    }

    func applicationDockMenu(_ sender: NSApplication) -> NSMenu? {
        Self.model?.desktop?.dockMenu()
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard let model = Self.model else { return .terminateNow }
        if model.settings.confirmQuitWhileDownloading, !confirmQuit(model) { return .terminateCancel }
        // Whichever is first: a disk that has stopped answering must not keep the app from quitting.
        // The last checkpoint is at most a few seconds old.
        var hasReplied = false
        func reply() {
            guard !hasReplied else { return }
            hasReplied = true
            sender.reply(toApplicationShouldTerminate: true)
        }
        func startPatience() -> Task<Void, Never> {
            Task { if (try? await Task.sleep(for: Self.quitPatience)) != nil { reply() } }
        }
        var patience = startPatience()
        Task {
            await model.shutDown()
            while let problem = await model.saveBeforeQuitting(), !hasReplied {
                // The owner may take a while to free some space; each try then gets its own time.
                patience.cancel()
                guard wantsAnotherTry(problem) else { break }
                patience = startPatience()
            }
            reply()
        }
        return .terminateLater
    }

    private func wantsAnotherTry(_ problem: String) -> Bool {
        Self.saveAlert(problem).runModal() == .alertFirstButtonReturn
    }

    static func saveAlert(_ problem: String) -> NSAlert {
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = String(localized: "Your download list could not be saved")
        alert.informativeText = problem
        alert.addButton(withTitle: String(localized: "Try Again"))
        alert.addButton(withTitle: String(localized: "Quit Anyway"))
        return alert
    }

    private func confirmQuit(_ model: AppModel) -> Bool {
        let running = model.boxes.values.map(\.row).filter(\.isRunning)
        guard !running.isEmpty else { return true }
        let alert = Self.quitAlert(active: running.count, nonResumable: running.count { $0.progress?.resumable == false })
        guard alert.runModal() == .alertFirstButtonReturn else { return false }
        if alert.suppressionButton?.state == .on {
            model.updateSettings { $0.confirmQuitWhileDownloading = false }
        }
        return true
    }

    static func quitAlert(active: Int, nonResumable: Int) -> NSAlert {
        let alert = NSAlert()
        alert.messageText = QuitWording.title(active: active)
        alert.informativeText = QuitWording.detail(active: active, nonResumable: nonResumable)
        alert.addButton(withTitle: String(localized: "Quit"))
        alert.addButton(withTitle: String(localized: "Cancel"))
        alert.showsSuppressionButton = true
        alert.suppressionButton?.title = String(localized: "Don’t ask again")
        return alert
    }
}
