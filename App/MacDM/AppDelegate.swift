import AppKit
import MacDMModels

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    static var model: AppModel?

    /// Set when the menu bar item (spec/06) exists: without it, closing the window quits.
    private let hasMenuBarItem = false

    func applicationDidFinishLaunching(_ notification: Notification) {
        guard let model = Self.model else { return }
        NSApp.servicesProvider = ServiceProvider.shared
        Task {
            await model.start()
            CaptureHub.shared.modelDidStart(model)
            #if DEBUG
            await Self.loadLaunchSample(model)
            #endif
        }
    }

    #if DEBUG
    /// `-MacDMSampleData demo` or `-MacDMSampleData 5000`.
    private static func loadLaunchSample(_ model: AppModel) async {
        guard let value = UserDefaults.standard.string(forKey: "MacDMSampleData"), let sample = model.services.sample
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
        !(hasMenuBarItem && Self.model?.settings.keepRunningWhenWindowCloses == true)
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows: Bool) -> Bool {
        // SwiftUI reopens the single window.
        true
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard let model = Self.model else { return .terminateNow }
        if model.settings.confirmQuitWhileDownloading, !confirmQuit(model) { return .terminateCancel }
        Task {
            await model.shutDown()
            sender.reply(toApplicationShouldTerminate: true)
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
