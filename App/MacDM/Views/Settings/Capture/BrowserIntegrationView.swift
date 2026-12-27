import SwiftUI

/// The way to the extension's steps, and the pairing token (spec/07 section 5). Embed it in a grouped
/// `Form`.
struct BrowserIntegrationView: View {
    let capture: CaptureSettingsModel
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        Section {
            Button("Set Up Browser Extension…") { openWindow(id: ExtensionSetupWindow.id) }
            HStack {
                Button("Copy Pairing Token") { Task { await capture.copyToken() } }
                    .disabled(capture.token == nil)
                if let message = capture.copyMessage {
                    Text(message).font(.footnote).foregroundStyle(.secondary)
                }
            }
        } header: {
            Text("Browser Extension")
        } footer: {
            Text("The steps for Chrome and its relatives and for Safari, one browser profile at a time.")
        }
    }
}
