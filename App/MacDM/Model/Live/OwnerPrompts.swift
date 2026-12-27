import AppKit
import MacDMModels

/// Questions from the post-processor, shown one at a time. Calling a question off (its download was
/// paused or removed, or the app is quitting) closes it and answers with what loses nothing.
@MainActor
final class OwnerPrompts: OwnerPrompting {
    typealias Present = @MainActor (_ name: String, _ folder: String) async -> DuplicateChoice

    typealias PresentPassword = @MainActor (_ archiveName: String, _ previousWasWrong: Bool) async -> ArchivePasswordReply?

    /// Set by the model. It returns early, with `.keepBoth`, when its task is cancelled.
    var present: Present?
    /// Returns nil when cancelled.
    var presentPassword: PresentPassword = PasswordAlert.ask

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

    func archivePassword(archiveName: String, previousWasWrong: Bool) async -> ArchivePasswordReply? {
        while isAsking { await withCheckedContinuation { waiting.append($0) } }
        isAsking = true
        defer {
            isAsking = false
            if !waiting.isEmpty { waiting.removeFirst().resume() }
        }
        guard !Task.isCancelled else { return nil }
        return await presentPassword(archiveName, previousWasWrong)
    }
}

/// "Password for base" (spec/09 section 5.4 step 6), as a sheet when there is a window for it.
@MainActor
enum PasswordAlert {
    static func ask(archiveName: String, previousWasWrong: Bool) async -> ArchivePasswordReply? {
        // Tests and development runs are never stopped by a question.
        guard !SystemHooks.isDisabled() else { return nil }
        let alert = NSAlert()
        alert.messageText = String(localized: "Password for “\(archiveName)”")
        let help = String(localized: "MacDM hands the password to 7-Zip privately. If only unar is installed, other programs on this Mac can see it while unar runs.")
        alert.informativeText = previousWasWrong
            ? String(localized: "That password was not right.") + "\n\n" + help : help

        let field = NSSecureTextField(frame: NSRect(x: 0, y: 28, width: 280, height: 24))
        let remember = NSButton(checkboxWithTitle: String(localized: "Remember for this set"), target: nil, action: nil)
        remember.frame = NSRect(x: 0, y: 0, width: 280, height: 20)
        let accessory = NSView(frame: NSRect(x: 0, y: 0, width: 280, height: 52))
        accessory.addSubview(field)
        accessory.addSubview(remember)
        alert.accessoryView = accessory
        alert.addButton(withTitle: String(localized: "Extract"))
        alert.addButton(withTitle: String(localized: "Cancel"))
        alert.window.initialFirstResponder = field

        NSApp.requestUserAttention(.informationalRequest)
        let response: NSApplication.ModalResponse
        if let window = NSApp.windows.first(where: { $0.isVisible && $0.canBecomeMain }) {
            response = await alert.answer(on: window)
        } else {
            NSApp.activate()
            response = alert.runModal()
        }
        guard response == .alertFirstButtonReturn else { return nil }
        return ArchivePasswordReply(password: field.stringValue, remember: remember.state == .on)
    }
}

extension NSAlert {
    /// Shown as a sheet; cancelling the task closes it.
    func answer(on window: NSWindow) async -> NSApplication.ModalResponse {
        let sheet = self.window
        return await withTaskCancellationHandler {
            if Task.isCancelled { return NSApplication.ModalResponse.cancel }
            return await withCheckedContinuation { continuation in
                beginSheetModal(for: window) { continuation.resume(returning: $0) }
            }
        } onCancel: {
            Task { @MainActor in
                if let parent = sheet.sheetParent { parent.endSheet(sheet, returnCode: .cancel) }
            }
        }
    }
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
