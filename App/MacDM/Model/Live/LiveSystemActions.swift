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
    /// Runs a program and returns its exit status and what it wrote to standard error.
    typealias Tool = @Sendable (_ executable: String, _ arguments: [String]) async throws -> (status: Int32, errors: String)

    /// Off in tests and wherever `MACDM_DISABLE_SYSTEM_HOOKS` is set: the Dock is then not told.
    var announcesDownloads = true
    /// Tests and development runs never put the Mac to sleep or shut it down.
    var hooksDisabled = SystemHooks.isDisabled()
    var tool: Tool = LiveSystemActions.run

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

    func sleep() async throws {
        try refuseWhenDisabled()
        guard try await tool("/usr/bin/pmset", ["sleepnow"]).status == 0 else {
            throw JobError(code: "sleepFailed", message: "The Mac could not be put to sleep.")
        }
    }

    /// Through System Events, which asks the owner's permission the first time (spec/09 section 7).
    func shutDown() async throws {
        try refuseWhenDisabled()
        let result = try await tool("/usr/bin/osascript", ["-e", "tell application \"System Events\" to shut down"])
        guard result.status != 0 else { return }
        if result.errors.contains("-1743") || result.errors.localizedCaseInsensitiveContains("not authori") {
            throw JobError(code: "automationDenied", message: "MacDM is not allowed to control System Events.")
        }
        throw JobError(code: "shutDownFailed", message: "The Mac could not be shut down.")
    }

    @MainActor
    func quit() async { NSApp.terminate(nil) }

    private func refuseWhenDisabled() throws {
        guard !hooksDisabled else {
            throw JobError(code: "actionUnavailable", message: "Sleep and shut down are off in this run of MacDM.")
        }
    }

    private static let run: Tool = { executable, arguments in
        let process = Process()
        process.executableURL = URL(filePath: executable)
        process.arguments = arguments
        let pipe = Pipe()
        process.standardError = pipe
        process.standardOutput = FileHandle.nullDevice
        process.standardInput = FileHandle.nullDevice
        let status: Int32 = try await withCheckedThrowingContinuation { continuation in
            process.terminationHandler = { continuation.resume(returning: $0.terminationStatus) }
            do {
                try process.run()
            } catch {
                process.terminationHandler = nil
                continuation.resume(throwing: error)
            }
        }
        // Both tools say a line or two at most, which the pipe holds until now.
        let errors = (try? pipe.fileHandleForReading.readToEnd()).flatMap { $0 } ?? Data()
        return (status, String(decoding: errors.prefix(4_096), as: UTF8.self))
    }
}
