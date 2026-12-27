import AppKit
import MacDMModels

/// Questions from the post-processor, shown one at a time. Calling a question off (its download was
/// paused or removed, or the app is quitting) closes it and answers with what loses nothing.
@MainActor
final class OwnerPrompts: OwnerPrompting {
    typealias Present = @MainActor (_ name: String, _ folder: String) async -> DuplicateChoice

    /// Set by the model. It returns early, with `.keepBoth`, when its task is cancelled.
    var present: Present?

    private var isAsking = false
    private var waiting: [CheckedContinuation<Void, Never>] = []

    nonisolated init() {}

    func duplicate(job: Job, existing: URL) async -> DuplicateChoice {
        while isAsking { await withCheckedContinuation { waiting.append($0) } }
        isAsking = true
        defer {
            isAsking = false
            if !waiting.isEmpty { waiting.removeFirst().resume() }
        }
        guard !Task.isCancelled, let present else { return .keepBoth }
        return await present(existing.lastPathComponent, existing.deletingLastPathComponent().lastPathComponent)
    }

    /// Asked by the extraction stage, which does not exist yet (WP22). nil means the owner cancelled.
    func archivePassword(archiveName: String, previousWasWrong: Bool) async -> ArchivePasswordReply? { nil }
}

/// The question as a sheet on the main window. AppKit makes it wait for any sheet already there.
@MainActor
enum DuplicateAlert {
    static func ask(name: String, folder: String, on window: NSWindow) async -> DuplicateChoice {
        let alert = NSAlert()
        alert.messageText = String(localized: "“\(name)” already exists in “\(folder)”.")
        alert.informativeText = String(localized: "The replaced or skipped file goes to the Trash.")
        alert.addButton(withTitle: String(localized: "Keep Both"))
        alert.addButton(withTitle: String(localized: "Replace"))
        alert.addButton(withTitle: String(localized: "Skip"))
        let sheet = alert.window
        let response = await withTaskCancellationHandler {
            if Task.isCancelled { return NSApplication.ModalResponse.cancel }
            return await withCheckedContinuation { continuation in
                alert.beginSheetModal(for: window) { continuation.resume(returning: $0) }
            }
        } onCancel: {
            Task { @MainActor in
                if let parent = sheet.sheetParent { parent.endSheet(sheet, returnCode: .cancel) }
            }
        }
        switch response {
        case .alertSecondButtonReturn: return .replace
        case .alertThirdButtonReturn: return .skip
        default: return .keepBoth
        }
    }
}
