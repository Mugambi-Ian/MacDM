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
            Section("The List") {
                Text("View > Show As, or the two buttons in the toolbar, shows the downloads one after the other or under the folders they are saved in. A selected folder stands for the downloads in it: Pause, Resume and Remove act on all of them.")
                Text("A completed download whose file was moved or deleted is in Deleted in the sidebar, and in no other list. It comes back when the file does. Download Again fetches it once more.")
            }
            Section("Browsers") {
                Text("With the MacDM extension, Safari, Chrome, Chromium, Brave, Edge, Arc and Vivaldi hand their downloads to MacDM. Help > Set Up Browser Extension has the steps for each browser and profile, and shows when it is connected. Which file types and sites are taken over is set in Settings > Capture.")
            }
            Section("Importing") {
                Text("File > Import from Browser lists downloads from the profiles of Chrome, Chromium, Brave, Edge, Arc and Vivaldi. Finished files stay where they are. Unfinished downloads arrive paused, and continue from the browser’s partial file where that is safe. Importing again adds nothing twice.")
                Text("For this MacDM reads only the names of the profiles and their download lists, not the rest of the history, passwords or cookies. To see whether its extension is loaded, it looks at the browser’s list of extensions. It never changes a browser’s files.")
                Text("File > Import from Download Manager brings over the lists of \(OtherAppWording.known), and HyperDM’s settings too. Complete files stay where they are. Everything unfinished arrives paused, and no torrent seeds by itself. Of an unfinished torrent MacDM clones what is there and checks it at the first start.")
                Text("MacDM never changes the other app’s files. Before you start an imported torrent in MacDM, stop it in the other app, or remove it there but keep its files. Otherwise both use the same files.")
                Text("Help > Welcome to MacDM shows the steps of the first launch again.")
            }
            Section("Torrents") {
                Text("Open a torrent file, or paste a magnet link. Choose the files and their priority before or after adding. A finished torrent seeds until the limit in Settings > Torrents, or its own in Torrent Info > Options.")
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
