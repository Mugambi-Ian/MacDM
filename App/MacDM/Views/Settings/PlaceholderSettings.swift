import SwiftUI

// Empty tabs, each to be replaced by the work package named beside it.

/// WP20.
struct VideoSettingsView: View {
    var body: some View { PlaceholderSettingsView(title: "Video", symbol: "play.rectangle") }
}

private struct PlaceholderSettingsView: View {
    let title: LocalizedStringKey
    let symbol: String

    var body: some View {
        ContentUnavailableView(title, systemImage: symbol,
                               description: Text("These settings arrive in a later update."))
    }
}
