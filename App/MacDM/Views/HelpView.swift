import MacDMModels
import SwiftUI

struct HelpView: View {
    private static let shortcuts: [(LocalizedStringKey, String)] = [
        ("New Download", "⌘N"), ("Add from Clipboard", "⇧⌘V"), ("Open Torrent File", "⌘O"), ("Add Feed", "⌥⌘N"), ("Find", "⌘F"), ("Show or Hide Sidebar", "⌃⌘S"),
        ("All, Active, Queued, Completed, Failed", "⌘1 – ⌘5"), ("All Torrents; Seeding, Downloading and Paused torrents", "⌘6 – ⌘9"), ("Resume", "⌘↩"), ("Pause", "⌘."),
        ("Start Now", "⌥⌘↩"), ("Retry", "⌘R"), ("Resume All", "⇧⌘↩"), ("Pause All", "⇧⌘."), ("Get Info", "⌘I"),
        ("Show in Finder", "⇧⌘R"), ("Copy Link", "⇧⌘C"), ("Move to Top or Bottom", "⌥⌘↑ ⌥⌘↓"),
        ("Limit Speed", "⌘L"), ("Open", "↩"), ("Quick Look", "Space"), ("Remove", "⌫"),
        ("Remove and Move Data to Trash", "⌘⌫"),
        ("Previous or Next Section in Torrent Info", "⇧⌘[ ⇧⌘]"), ("Choose or Skip Files in Torrent Info", "Space"),
    ]

    var body: some View {
        Form {
            Section("Keyboard Shortcuts") {
                ForEach(Array(Self.shortcuts.enumerated()), id: \.offset) { _, entry in
                    LabeledContent { Text(verbatim: entry.1) } label: { Text(entry.0) }
                }
            }
            Section("Adding Downloads") {
                Text("Paste or type links in New Download, one in each line, or drag them to the MacDM window or its Dock icon. Several links can be separate downloads or mirrors of one file. MacDM can also offer links you copy: turn that on in Settings > Capture.")
            }
            Section("Browsers") {
                Text("With the MacDM extension, Safari, Chrome, Brave, Edge and Arc hand their downloads to MacDM. Install it from Settings > Capture, where the steps are, and paste the pairing token into its options. Which file types and sites are taken over is set there too.")
            }
            Section("Torrents") {
                Text("Open a torrent file, or paste a magnet link. Choose the files and their order of importance before or after adding. A finished torrent seeds until the limit in Settings > Torrents, or its own in Torrent Info > Options.")
                Text("Torrent Info shows trackers, peers, files, pieces and speed. Limits, download order, Set Location, Rename and Check Files are in Download > Torrent. If files were moved or deleted, Locate finds them again and Download Again fetches them.")
                Text("File > Create Torrent makes a torrent from a file or folder. The watch folder, blocklist, queue limits and proxy for torrents are in Settings > Torrents.")
            }
            Section("Search and Feeds") {
                Text("Search asks only the Torznab-compatible addresses you add in Settings > Search. A feed (RSS or Atom) adds new items that match its filters by itself; choose Add Feed in the File menu.")
            }
            Section("After a Download") {
                Text("MacDM can check a SHA-256 checksum, extract archives, open or reveal the file, and run a command or webhook. Choose what happens in Settings > After Download. If an archive could not be extracted, its row says why.")
            }
            Section("Speed and Schedule") {
                Text("A limit for all downloads, hours for downloading, and pausing on hotspots and Low Data Mode networks are in Settings > Speed & Schedule. The limit for one download is in the Download menu.")
            }
        }
        .formStyle(.grouped)
    }
}
