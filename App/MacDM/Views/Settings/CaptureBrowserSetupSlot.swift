import SwiftUI

/// The place in the Capture tab for the browser install steps (spec/07 section 5). Its body goes
/// inside a grouped `Form`: the integrator replaces it with the view from `Capture/`.
struct CaptureBrowserSetupSlot: View {
    var body: some View {
        Section("Set Up a Browser") {
            Text("Install steps arrive in a later update.")
                .foregroundStyle(.secondary)
        }
    }
}
