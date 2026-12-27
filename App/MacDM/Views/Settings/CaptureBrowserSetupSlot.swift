import SwiftUI

/// The browser install steps inside the Capture tab's grouped `Form` (spec/07 section 5).
struct CaptureBrowserSetupSlot: View {
    let model: AppModel

    var body: some View {
        BrowserIntegrationView(model: model, tokens: Self.tokens(from: CaptureSettingsServices.control))
    }

    /// Nil while there is no server, which leaves "Copy Pairing Token" unavailable.
    static func tokens(from control: any CaptureControlling) -> (any PairingTokenProviding)? {
        control is UnavailableCapture ? nil : ControlTokens(control: control)
    }

    private struct ControlTokens: PairingTokenProviding {
        let control: any CaptureControlling
        func token() async throws -> String { try await control.token() }
    }
}
