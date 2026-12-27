import SafariServices
import Security
import SwiftUI

/// The browser-integration rows of the Capture tab (spec/07 sections 5.1 and 5.2). Embed it in a
/// grouped `Form`.
struct BrowserIntegrationView: View {
    let model: AppModel
    let capture: CaptureSettingsModel
    var browsers: [ChromiumBrowser] = ChromiumBrowser.installed()
    @State private var notice: String?

    var body: some View {
        Section("Chromium Browsers") {
            if browsers.isEmpty {
                Text("No Chrome, Brave, Edge, or Arc was found.")
                    .foregroundStyle(.secondary)
            }
            ForEach(browsers) { browser in
                DisclosureGroup(browser.name) {
                    VStack(alignment: .leading, spacing: 4) {
                        Text("1. In \(browser.name), type \(browser.extensionsPage) in the address bar.")
                        Text("2. Turn on Developer Mode.")
                        Text("3. Click “Load unpacked” and choose the extension folder.")
                        Text("4. Open the extension’s options and paste the pairing token.")
                    }
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
            }
            Button("Show Extension Folder") { showFolder() }
            HStack {
                Button("Copy Pairing Token") { Task { await capture.copyToken() } }
                    .disabled(capture.token == nil)
                if let message = capture.copyMessage {
                    Text(message).font(.footnote).foregroundStyle(.secondary)
                }
            }
            Text("Chromium browsers may remind you to disable developer mode extensions when they start.")
                .font(.footnote)
                .foregroundStyle(.secondary)
        }
        Section("Safari") {
            Button("Open Safari Extension Settings") { openSafariSettings() }
            Text("Turn on MacDM, then allow it on every website. Paste the pairing token in its options.")
            if Self.isSignedWithoutTeam {
                Text("Safari needs Develop > Allow Unsigned Extensions each time it is opened.")
            } else {
                Text("If Safari does not list MacDM, turn on Develop > Allow Unsigned Extensions. Safari turns it off when it quits.")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }
            if let notice {
                Text(notice)
                    .foregroundStyle(.secondary)
            }
        }
    }

    /// True for an ad-hoc signature, which Safari accepts only with unsigned extensions allowed.
    static let isSignedWithoutTeam: Bool = {
        var code: SecCode?
        var staticCode: SecStaticCode?
        var information: CFDictionary?
        guard SecCodeCopySelf([], &code) == errSecSuccess, let code,
              SecCodeCopyStaticCode(code, [], &staticCode) == errSecSuccess, let staticCode,
              SecCodeCopySigningInformation(staticCode, SecCSFlags(rawValue: kSecCSSigningInformation),
                                            &information) == errSecSuccess,
              let values = information as? [String: Any]
        else { return false }
        return values[kSecCodeInfoTeamIdentifier as String] == nil
    }()

    private func showFolder() {
        do {
            guard let installer = ExtensionInstaller.bundled(into: model.support.paths) else {
                throw ExtensionInstaller.Failure.noBundledExtension
            }
            try installer.installIfNewer()
            model.system.reveal([installer.destination])
            notice = nil
        } catch {
            notice = String(localized: "The extension folder could not be prepared. Reinstall MacDM.")
        }
    }

    private func openSafariSettings() {
        // The async form: Safari answers on its own queue, which a completion handler written
        // here would not expect.
        Task {
            do {
                try await SFSafariApplication.showPreferencesForExtension(
                    withIdentifier: ExtensionInstaller.safariExtensionIdentifier)
                notice = nil
            } catch {
                notice = String(localized: "Safari could not open the settings. Open Safari > Settings > Extensions.")
            }
        }
    }
}
