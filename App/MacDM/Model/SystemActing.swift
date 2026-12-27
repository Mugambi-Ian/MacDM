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
}

struct WorkspaceActions: SystemActing {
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
                _ = try await NSWorkspace.shared.recycle([url])
            } catch {
                // A file that is already gone is not a failure.
                if FileManager.default.fileExists(atPath: url.path(percentEncoded: false)) { failed.append(url) }
            }
        }
        return failed
    }
}
