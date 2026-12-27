import AppKit
import SwiftUI

/// The system token field. A token ends at Return, not at a comma, which regular expressions use.
struct FeedTokenField: NSViewRepresentable {
    @Binding var tokens: [String]
    let label: String

    func makeCoordinator() -> Coordinator { Coordinator(tokens: $tokens) }

    func makeNSView(context: Context) -> NSTokenField {
        let field = NSTokenField()
        field.tokenizingCharacterSet = .newlines
        field.delegate = context.coordinator
        field.objectValue = tokens
        field.setAccessibilityLabel(label)
        field.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        return field
    }

    func updateNSView(_ field: NSTokenField, context: Context) {
        context.coordinator.tokens = $tokens
        // Not while the owner is typing in it.
        if field.currentEditor() == nil { field.objectValue = tokens }
    }

    @MainActor
    final class Coordinator: NSObject, NSTokenFieldDelegate {
        var tokens: Binding<[String]>

        init(tokens: Binding<[String]>) { self.tokens = tokens }

        func controlTextDidChange(_ notification: Notification) { read(notification) }
        func controlTextDidEndEditing(_ notification: Notification) { read(notification) }

        /// The text still being typed counts too, so that pressing the sheet's button keeps it.
        private func read(_ notification: Notification) {
            guard let field = notification.object as? NSTokenField, let values = field.objectValue as? [Any] else { return }
            tokens.wrappedValue = values.compactMap { $0 as? String }
                .map { $0.trimmingCharacters(in: .whitespaces) }
                .filter { !$0.isEmpty }
        }
    }
}
