import SwiftUI

/// Placeholder for the main window (spec/05), built in WP6.
struct MainWindow: View {
    var body: some View {
        NavigationSplitView {
            List {
                Label("All", systemImage: "tray.full")
            }
            .navigationSplitViewColumnWidth(min: 180, ideal: 200, max: 280)
        } detail: {
            ContentUnavailableView(
                "No Downloads",
                systemImage: "arrow.down.circle",
                description: Text("Paste a link, drag one here, or click +"))
        }
        .frame(minWidth: 720, minHeight: 420)
    }
}
