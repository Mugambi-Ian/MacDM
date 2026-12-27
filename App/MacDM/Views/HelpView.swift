import MacDMModels
import SwiftUI

struct HelpView: View {
    private static let shortcuts: [(LocalizedStringKey, String)] = [
        ("New Download", "⌘N"), ("Add from Clipboard", "⇧⌘V"), ("Find", "⌘F"), ("Show or Hide Sidebar", "⌃⌘S"),
        ("All, Active, Queued, Completed, Failed", "⌘1 – ⌘5"), ("All Torrents; Seeding, Downloading and Paused torrents", "⌘6 – ⌘9"), ("Resume", "⌘↩"), ("Pause", "⌘."),
        ("Start Now", "⌥⌘↩"), ("Retry", "⌘R"), ("Resume All", "⇧⌘↩"), ("Pause All", "⇧⌘."), ("Get Info", "⌘I"),
        ("Show in Finder", "⇧⌘R"), ("Copy Link", "⇧⌘C"), ("Move to Top or Bottom", "⌥⌘↑ ⌥⌘↓"),
        ("Limit Speed", "⌘L"), ("Open", "↩"), ("Quick Look", "Space"), ("Remove", "⌫"),
        ("Remove and Delete File", "⌘⌫"),
        ("Previous or Next Section in Torrent Info", "⇧⌘[ ⇧⌘]"), ("Choose or Skip Files in Torrent Info", "Space"),
    ]

    var body: some View {
        Form {
            Section("Keyboard Shortcuts") {
                ForEach(Array(Self.shortcuts.enumerated()), id: \.offset) { _, entry in
                    LabeledContent { Text(verbatim: entry.1) } label: { Text(entry.0) }
                }
            }
            Section("Browser Set-up") {
                Text("Browser capture is not available in this version. Copy a link in your browser, then choose Add from Clipboard, or drag the link to the MacDM window or Dock icon.")
            }
        }
        .formStyle(.grouped)
    }
}
