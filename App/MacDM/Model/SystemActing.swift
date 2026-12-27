import AppKit
import MacDMModels
import SafariServices

/// What the model asks of the rest of the system, so tests can watch instead.
@MainActor
protocol SystemActing {
    func open(_ url: URL)
    func reveal(_ urls: [URL])
    func copy(_ text: String)
    /// Marked so that clipboard histories that honour the mark do not keep it.
    func copyConcealed(_ text: String)
    func pasteboardText() -> String?
    /// Moves files to the Trash; returns the ones that could not be moved.
    func recycle(_ urls: [URL]) async -> [URL]
    /// An open panel on the window in front. nil: cancelled.
    func choose(_ choice: FileChoice) async -> URL?
    /// A save panel, which has asked before anything is replaced.
    func chooseOutput(_ name: String) async -> URL?
    /// Opens an app, or brings it forward, with these arguments. False when it could not be opened.
    func openApplication(_ bundleIdentifier: String, arguments: [String]) async -> Bool
    /// Safari's settings, at MacDM's extension.
    func openSafariExtensionSettings() async -> Bool
    /// Which of these files and folders are no longer there. One on a disk that is not connected
    /// is not among them: nobody deleted it.
    func missing(_ paths: [String]) async -> Set<String>
}

/// With the system hooks off it opens nothing and leaves the pasteboard alone.
struct WorkspaceActions: SystemActing {
    var hooksDisabled = SystemHooks.isDisabled()

    func choose(_ choice: FileChoice) async -> URL? {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = choice.kind != .file
        panel.canChooseFiles = choice.kind != .folder
        panel.canCreateDirectories = choice.kind == .folder
        panel.allowsMultipleSelection = false
        if let prompt = choice.prompt { panel.prompt = prompt }
        if let message = choice.message { panel.message = message }
        if let directory = choice.directory { panel.directoryURL = URL(filePath: directory, directoryHint: .isDirectory) }
        return await Self.ask(panel) ? panel.url : nil
    }

    func chooseOutput(_ name: String) async -> URL? {
        let panel = NSSavePanel()
        panel.nameFieldStringValue = name
        panel.allowedContentTypes = [.torrent]
        return await Self.ask(panel) ? panel.url : nil
    }

    private static func ask(_ panel: NSSavePanel) async -> Bool {
        if let window = NSApp.keyWindow { return await panel.beginSheetModal(for: window) == .OK }
        return panel.runModal() == .OK
    }

    func openApplication(_ bundleIdentifier: String, arguments: [String]) async -> Bool {
        guard !hooksDisabled, let app = NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleIdentifier) else { return false }
        let configuration = NSWorkspace.OpenConfiguration()
        configuration.arguments = arguments
        // A running browser gets the arguments only from a second copy, which hands them over and ends.
        configuration.createsNewApplicationInstance = !arguments.isEmpty
        return (try? await NSWorkspace.shared.openApplication(at: app, configuration: configuration)) != nil
    }

    func openSafariExtensionSettings() async -> Bool {
        guard !hooksDisabled else { return false }
        // The async form: Safari answers on its own queue.
        return (try? await SFSafariApplication.showPreferencesForExtension(
            withIdentifier: ExtensionInstaller.safariExtensionIdentifier)) != nil
    }

    func open(_ url: URL) {
        guard !hooksDisabled else { return }
        NSWorkspace.shared.open(url)
    }

    func reveal(_ urls: [URL]) {
        guard !hooksDisabled else { return }
        NSWorkspace.shared.activateFileViewerSelecting(urls)
    }

    func copy(_ text: String) {
        guard !hooksDisabled else { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
    }

    func copyConcealed(_ text: String) {
        guard !hooksDisabled else { return }
        copy(text)
        NSPasteboard.general.setData(Data(), forType: NSPasteboard.PasteboardType("org.nspasteboard.ConcealedType"))
    }

    func pasteboardText() -> String? {
        guard !hooksDisabled else { return nil }
        let pasteboard = NSPasteboard.general
        return pasteboard.string(forType: .string) ?? pasteboard.string(forType: .URL)
    }

    func missing(_ paths: [String]) async -> Set<String> {
        await Task.detached(priority: .utility) { Self.missing(among: paths) }.value
    }

    nonisolated static func missing(among paths: [String], files: FileManager = .default) -> Set<String> {
        var disks: [String: Bool] = [:]
        return Set(paths.filter { path in
            guard !files.fileExists(atPath: path) else { return false }
            let parts = (path as NSString).pathComponents
            guard parts.count > 3, parts[1] == "Volumes" else { return true }
            let disk = "/Volumes/" + parts[2]
            if disks[disk] == nil { disks[disk] = files.fileExists(atPath: disk) }
            return disks[disk] ?? true
        })
    }

    func recycle(_ urls: [URL]) async -> [URL] {
        var failed: [URL] = []
        for url in urls {
            do {
                try await Trash.move(url)
            } catch {
                // A file that is already gone is not a failure.
                if FileManager.default.fileExists(atPath: url.path(percentEncoded: false)) { failed.append(url) }
            }
        }
        return failed
    }
}
