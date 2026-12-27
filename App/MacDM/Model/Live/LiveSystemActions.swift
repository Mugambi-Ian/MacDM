import AppKit
import MacDMModels

/// The Trash, for both the post-processor and the Remove commands.
enum Trash {
    @MainActor
    static func move(_ item: URL) async throws {
        _ = try await NSWorkspace.shared.recycle([item])
    }
}

/// What the core asks of macOS.
struct LiveSystemActions: SystemActions {
    /// Off in tests and wherever `MACDM_DISABLE_SYSTEM_HOOKS` is set: the Dock is then not told.
    var announcesDownloads = true

    @MainActor
    func open(_ file: URL) async { NSWorkspace.shared.open(file) }

    @MainActor
    func reveal(_ files: [URL]) async { NSWorkspace.shared.activateFileViewerSelecting(files) }

    func moveToTrash(_ item: URL) async throws { try await Trash.move(item) }

    /// The Dock's Downloads stack bounces, as it does for Safari.
    func downloadFinished(_ file: URL) async {
        guard announcesDownloads else { return }
        DistributedNotificationCenter.default().post(
            name: Notification.Name("com.apple.DownloadFileFinished"), object: file.path(percentEncoded: false))
    }

    /// Nothing in the core asks for these before the after-all actions exist (WP23, spec/09 section 7).
    func sleep() async throws { throw Self.unavailable }
    func shutDown() async throws { throw Self.unavailable }

    @MainActor
    func quit() async { NSApp.terminate(nil) }

    private static let unavailable = JobError(
        code: "actionUnavailable", message: "Sleep and shut down after downloading are not available yet.")
}
