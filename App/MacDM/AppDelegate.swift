import AppKit
import MacDMModels

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    static var model: AppModel?
    static let quitPatience = Duration.seconds(20)

    func applicationDidFinishLaunching(_ notification: Notification) {
        guard let model = Self.model else { return }
        NSApp.servicesProvider = ServiceProvider.shared
        if LoginLaunch.isLoginItem(NSAppleEventManager.shared().currentAppleEvent) {
            model.desktop?.suppressMainWindow()
        }
        // Refreshes the unpacked extension folder; a failure is retried from Settings.
        let extensionInstaller = ExtensionInstaller.bundled(into: model.support.paths)
        Task.detached { _ = try? extensionInstaller?.installIfNewer() }
        Task {
            await model.start()
            model.desktop?.start()
            CaptureHub.shared.modelDidStart(model)
            #if DEBUG
            await Self.loadLaunchSample(model)
            #endif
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

    /// Dock drops and "Open With": links and link files. `macdm:` links go to the capture hub.
    func application(_ application: NSApplication, open urls: [URL]) {
        CaptureHub.shared.open(urls)
        Self.model?.receive(LinkInput.urls(opened: urls), origin: .dragDrop)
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
        Task {
            await model.shutDown()
            reply()
        }
        Task {
            try? await Task.sleep(for: Self.quitPatience)
            reply()
        }
        return .terminateLater
    }

    private func confirmQuit(_ model: AppModel) -> Bool {
        let running = model.boxes.values.map(\.row).filter(\.isRunning)
        guard !running.isEmpty else { return true }
        let alert = NSAlert()
        alert.messageText = QuitWording.message(active: running.count,
                                                nonResumable: running.count { $0.progress?.resumable == false })
        alert.addButton(withTitle: String(localized: "Quit"))
        alert.addButton(withTitle: String(localized: "Cancel"))
        alert.showsSuppressionButton = true
        alert.suppressionButton?.title = String(localized: "Don't ask again")
        guard alert.runModal() == .alertFirstButtonReturn else { return false }
        if alert.suppressionButton?.state == .on {
            model.updateSettings { $0.confirmQuitWhileDownloading = false }
        }
        return true
    }
}
