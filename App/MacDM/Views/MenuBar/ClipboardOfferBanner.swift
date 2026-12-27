import AppKit
import SwiftUI

/// The strip above the table while a copied link waits for an answer (spec/06 section 2.3). It also
/// tells the desktop services which window is the main one and how to open it again.
struct ClipboardOfferBanner: ViewModifier {
    let model: AppModel
    @Environment(\.openWindow) private var openWindow

    func body(content: Content) -> some View {
        content
            .safeAreaInset(edge: .top, spacing: 0) {
                if let pending = model.desktop?.offer {
                    ClipboardOfferRow(model: model, pending: pending)
                        .padding(.horizontal, 12)
                        .padding(.vertical, 6)
                        .background(.bar)
                        .overlay(alignment: .bottom) { Divider() }
                }
            }
            .background(WindowReader { model.desktop?.attach($0) })
            .onAppear {
                let open = openWindow
                model.desktop?.openWindow = { open(id: "main") }
            }
    }
}

/// Also used in the menu bar panel.
struct ClipboardOfferRow: View {
    let model: AppModel
    let pending: ClipboardWatcher.Pending

    var body: some View {
        HStack {
            Image(systemName: "doc.on.clipboard")
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 1) {
                Text(pending.offer.fileName)
                    .lineLimit(1)
                    .truncationMode(.middle)
                Text(detail)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            Spacer(minLength: 8)
            Button("Download") { Task { await model.desktop?.acceptOffer(pending.offer.id) } }
                .buttonStyle(.borderedProminent)
            Button("Dismiss") { model.desktop?.dismissOffer(pending.offer.id) }
        }
        .controlSize(.small)
    }

    private var detail: String {
        let host = pending.offer.url.host() ?? String(localized: "Magnet link")
        return pending.others.isEmpty ? host : String(localized: "\(host), and \(pending.others.count) more")
    }
}

private struct WindowReader: NSViewRepresentable {
    let found: (NSWindow) -> Void

    func makeNSView(context: Context) -> ReaderView { ReaderView(found: found) }
    func updateNSView(_ view: ReaderView, context: Context) {}

    final class ReaderView: NSView {
        private let found: (NSWindow) -> Void

        init(found: @escaping (NSWindow) -> Void) {
            self.found = found
            super.init(frame: .zero)
        }

        @available(*, unavailable)
        required init?(coder: NSCoder) { nil }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            if let window { found(window) }
        }
    }
}
