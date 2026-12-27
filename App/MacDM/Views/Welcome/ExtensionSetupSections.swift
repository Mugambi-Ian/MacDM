import MacDMImport
import Security
import SwiftUI

/// The steps for MacDM's browser extension, as sections of a grouped `Form`: in the welcome window
/// and in a window of its own.
struct ExtensionSetupSections: View {
    @Bindable var setup: ExtensionSetupModel

    var body: some View {
        if let problem = setup.captureProblem { captureOff(problem) }
        Section {
            Picker("Browser", selection: $setup.selectedID) {
                ForEach(setup.targets) { Text(verbatim: $0.title).tag($0.id) }
            }
            if case .profile = setup.selected {
                LabeledContent("Extension") {
                    StatusLabel(text: setup.extensionText, isGood: setup.states[setup.selectedID] == .loaded)
                }
            }
            LabeledContent("Connection") {
                StatusLabel(text: setup.connectionText, isGood: setup.isConnected(setup.selected))
            }
        } footer: {
            if case .profile = setup.selected {
                Text("This is updated while the window is open. A browser may save its list of extensions only a while after you load one.")
            } else {
                Text("This is updated while the window is open.")
            }
        }
        if setup.selected == .safari { safari } else { chromium(setup.selected.browserName) }
    }

    private func captureOff(_ problem: String) -> some View {
        Section {
            LabeledContent {
                if setup.canTurnOnCapture {
                    Button("Turn On") { Task { await setup.turnOnCapture() } }
                } else {
                    SettingsLink { Text("Open Settings…") }
                }
            } label: {
                Label("Downloads from browsers are not accepted", systemImage: "exclamationmark.triangle")
                Text(verbatim: problem)
            }
        }
    }

    // MARK: Chrome and its relatives

    @ViewBuilder private func chromium(_ name: String) -> some View {
        Section("Steps") {
            StepRow(number: 1, title: Text("Open the extensions page in \(name)."), note: setup.notes[.page]) {
                Button("Open Page") { Task { await setup.openExtensionsPage() } }
                    .accessibilityLabel("Open the extensions page in \(name)")
            }
            StepRow(number: 2, title: Text("Turn on Developer mode in the top right corner of the page."),
                    detail: Text("In some browsers it is at the side.")) {
                DeveloperModePicture()
            }
            StepRow(number: 3, title: Text("Click “Load unpacked”, and choose MacDM’s extension folder."), note: setup.notes[.folder]) {
                Button("Show Folder") { setup.showFolder() }
                    .accessibilityLabel("Show the extension folder in the Finder and copy its path")
            }
            pairing(4)
        }
        Section {} footer: {
            Text("\(name) may remind you about developer mode extensions when it starts. MacDM never changes a browser’s files or settings.")
        }
    }

    // MARK: Safari

    @ViewBuilder private var safari: some View {
        Section("Steps") {
            StepRow(number: 1, title: Text("Choose Safari > Settings > Advanced, and turn on “Show features for web developers”."),
                    detail: Self.isSignedWithoutTeam ? nil : Text("Try step 3 first. Steps 1 and 2 are only needed if MacDM is not in the list.")) { EmptyView() }
            StepRow(number: 2, title: Text("In the Developer tab, turn on “Allow unsigned extensions”."),
                    detail: Text("Safari turns it off when it quits.")) { EmptyView() }
            StepRow(number: 3, title: Text("In the Extensions tab, turn on MacDM and allow it on every website."), note: setup.notes[.safari]) {
                Button("Open Settings") { Task { await setup.openSafariSettings() } }
                    .accessibilityLabel("Open Safari’s extension settings")
            }
            pairing(4)
        }
    }

    private func pairing(_ number: Int) -> some View {
        StepRow(number: number, title: Text("Open the MacDM extension’s options, paste the pairing token, and click Test."),
                detail: Text("The token lets only your browsers hand downloads to MacDM."), note: setup.notes[.token]) {
            Button("Copy Token") { Task { await setup.copyToken() } }
                .disabled(setup.capture.token == nil)
                .accessibilityLabel("Copy the pairing token")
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
}

private struct StatusLabel: View {
    let text: String
    let isGood: Bool

    var body: some View {
        Label {
            Text(verbatim: text)
        } icon: {
            Image(systemName: isGood ? "checkmark.circle.fill" : "circle.dashed")
                .foregroundStyle(isGood ? AnyShapeStyle(.green) : AnyShapeStyle(.secondary))
        }
        .labelStyle(.titleAndIcon)
    }
}

private struct StepRow<Control: View>: View {
    let number: Int
    let title: Text
    var detail: Text?
    var note: String?
    @ViewBuilder let control: Control

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 10) {
            Image(systemName: "\(number).circle.fill")
                .foregroundStyle(.tint)
                .font(.title3)
                .accessibilityLabel("Step \(number)")
            VStack(alignment: .leading, spacing: 3) {
                title.fixedSize(horizontal: false, vertical: true)
                detail?.font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                if let note {
                    Text(verbatim: note).font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                }
            }
            .accessibilityElement(children: .combine)
            Spacer(minLength: 12)
            control
        }
    }
}

/// What to look for on the browser's page.
private struct DeveloperModePicture: View {
    var body: some View {
        HStack(spacing: 6) {
            Text("Developer mode").font(.caption)
            Capsule()
                .fill(.tint)
                .frame(width: 26, height: 14)
                .overlay(alignment: .trailing) { Circle().fill(.white).padding(2) }
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 5)
        .background(.quaternary, in: .rect(cornerRadius: 6))
        .accessibilityHidden(true)
    }
}

/// Settings > Capture and Help open this by itself.
struct ExtensionSetupWindow: View {
    static let id = "extensionSetup"
    @State private var setup: ExtensionSetupModel
    @Environment(\.dismissWindow) private var dismissWindow

    init(setup: ExtensionSetupModel) { _setup = State(initialValue: setup) }

    var body: some View {
        VStack(spacing: 0) {
            Form { ExtensionSetupSections(setup: setup) }
                .formStyle(.grouped)
            Divider()
            HStack {
                Spacer()
                Button("Done") { dismissWindow(id: Self.id) }.keyboardShortcut(.defaultAction)
            }
            .padding(20)
        }
        .frame(width: 580, height: 620)
        .onExitCommand { dismissWindow(id: Self.id) }
        .task { await setup.watch() }
    }
}
