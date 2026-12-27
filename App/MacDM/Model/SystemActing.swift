import AppKit
import MacDMModels

/// What the model asks of the rest of the system, so tests can watch instead.
@MainActor
protocol SystemActing {
    func open(_ url: URL)
    func reveal(_ urls: [URL])
    func copy(_ text: String)
    func pasteboardText() -> String?
    /// Moves files to the Trash; returns the ones that could not be moved.
    func recycle(_ urls: [URL]) async -> [URL]
    /// An open panel on the window in front. nil: cancelled.
    func choose(_ choice: FileChoice) async -> URL?
    /// A save panel, which has asked before anything is replaced.
    func chooseOutput(_ name: String) async -> URL?
}

struct WorkspaceActions: SystemActing {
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

    func open(_ url: URL) {
        NSWorkspace.shared.open(url)
    }

    func reveal(_ urls: [URL]) {
        NSWorkspace.shared.activateFileViewerSelecting(urls)
    }

    func copy(_ text: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
    }

    func pasteboardText() -> String? {
        let pasteboard = NSPasteboard.general
        return pasteboard.string(forType: .string) ?? pasteboard.string(forType: .URL)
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
