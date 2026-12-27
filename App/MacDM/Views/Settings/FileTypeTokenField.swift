import AppKit
import SwiftUI

/// The system token field. SwiftUI has none.
struct FileTypeTokenField: NSViewRepresentable {
    let tokens: [String]
    /// Called when editing ends.
    let commit: ([String]) -> Void

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeNSView(context: Context) -> NSTokenField {
        let field = NSTokenField()
        field.delegate = context.coordinator
        field.tokenizingCharacterSet = CharacterSet(charactersIn: ",; ")
        field.cell?.wraps = true
        field.cell?.isScrollable = false
        field.lineBreakMode = .byWordWrapping
        field.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        field.setAccessibilityLabel(String(localized: "File types to capture"))
        field.objectValue = tokens
        context.coordinator.shown = tokens
        return field
    }

    func updateNSView(_ field: NSTokenField, context: Context) {
        context.coordinator.commit = commit
        // Only an outside change may replace the text, or typing would be undone.
        if context.coordinator.shown != tokens {
            context.coordinator.shown = tokens
            field.objectValue = tokens
        }
    }

    func sizeThatFits(_ proposal: ProposedViewSize, nsView: NSTokenField, context: Context) -> CGSize? {
        guard let width = proposal.width, width.isFinite, width > 0, let cell = nsView.cell else { return nil }
        let height = cell.cellSize(forBounds: NSRect(x: 0, y: 0, width: width, height: 10_000)).height
        return CGSize(width: width, height: min(max(height, 22), 400))
    }

    static func dismantleNSView(_ field: NSTokenField, coordinator: Coordinator) {
        coordinator.save(field)
    }

    @MainActor
    final class Coordinator: NSObject, NSTokenFieldDelegate {
        var shown: [String] = []
        var commit: ([String]) -> Void = { _ in }

        func controlTextDidEndEditing(_ notification: Notification) {
            if let field = notification.object as? NSTokenField { save(field) }
        }

        func save(_ field: NSTokenField) {
            field.validateEditing()
            guard let words = field.objectValue as? [String], words != shown else { return }
            shown = words
            commit(words)
        }
    }
}
