import MacDMModels
import SwiftUI

/// The first-launch window (spec/14).
struct WelcomeView: View {
    static let id = "welcome"
    let model: AppModel
    @Bindable var welcome: WelcomeModel
    var close: () -> Void = {}
    @State private var choosingFolder = false

    var body: some View {
        VStack(spacing: 0) {
            content
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            Divider()
            footer
        }
        .frame(width: 620, height: 600)
        .fileImporter(isPresented: $choosingFolder, allowedContentTypes: [.folder]) { result in
            if case .success(let url) = result { welcome.chooseFolder(url.path(percentEncoded: false)) }
        }
    }

    @ViewBuilder private var content: some View {
        switch welcome.step {
        case .welcome: greeting
        case .importing:
            page("Import Your Downloads", "Bring over what you already have. Nothing is moved or changed where it comes from, and imported downloads do not start by themselves.") {
                ManagerImportSections(session: welcome.managers, removesCompletedAfterDays: model.settings.removeCompletedAfterDays, isAlone: false)
                BrowserImportSections(session: welcome.browsers, removesCompletedAfterDays: model.settings.removeCompletedAfterDays)
            }
            .task { await welcome.prepareImport() }
        case .browserExtension:
            page("Connect Your Browser", "With the MacDM extension, downloads you start in the browser go to MacDM. Browsers let only you install it.") {
                ExtensionSetupSections(setup: welcome.setup)
            }
            .task { await welcome.setup.watch() }
        case .done:
            page("You’re Ready", "Paste a link with File > Add from Clipboard, or drag one to the window.") {
                Section {
                    ForEach(welcome.outcomes) { outcome in
                        Label {
                            Text(verbatim: outcome.title)
                            Text(verbatim: outcome.detail)
                        } icon: {
                            Image(systemName: outcome.isDone ? "checkmark.circle.fill" : "minus.circle")
                                .foregroundStyle(outcome.isDone ? AnyShapeStyle(.green) : AnyShapeStyle(.secondary))
                                .accessibilityLabel(outcome.isDone ? "Done" : "Not done")
                        }
                    }
                } footer: {
                    Text("To see these steps again, choose Help > Welcome to MacDM.")
                }
            }
        }
    }

    private func page(_ title: LocalizedStringKey, _ detail: LocalizedStringKey, @ViewBuilder _ sections: () -> some View) -> some View {
        VStack(spacing: 0) {
            VStack(alignment: .leading, spacing: 4) {
                Text(title).font(.title2.bold()).accessibilityAddTraits(.isHeader)
                Text(detail).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding([.horizontal, .top], 20)
            .padding(.bottom, 6)
            Form { sections() }.formStyle(.grouped)
        }
    }

    // MARK: Welcome

    private var greeting: some View {
        VStack(spacing: 14) {
            Spacer()
            Image(nsImage: NSApp.applicationIconImage)
                .resizable()
                .frame(width: 112, height: 112)
                .accessibilityHidden(true)
            Text("Welcome to MacDM").font(.largeTitle.bold()).accessibilityAddTraits(.isHeader)
            Text("MacDM downloads files and torrents, and continues them after a break.\nIt can take over the downloads you start in your browser.")
                .multilineTextAlignment(.center)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            Spacer()
            Form {
                LabeledContent("Save downloads in") {
                    HStack {
                        FolderLabel(path: model.settings.downloadDirectory)
                        Button("Choose…") { choosingFolder = true }
                    }
                }
            }
            .formStyle(.grouped)
            .scrollDisabled(true)
            .frame(width: 460, height: 90)
            Spacer()
        }
        .padding(.horizontal, 20)
    }

    // MARK: Footer

    private var footer: some View {
        HStack {
            Text("Step \(welcome.step.rawValue + 1) of \(WelcomeModel.Step.allCases.count)")
                .foregroundStyle(.secondary)
            Spacer()
            if welcome.step != .welcome {
                Button("Back") { welcome.back() }.disabled(!welcome.canGoBack)
            }
            if welcome.canPassOver {
                Button("Not Now", role: .cancel) { if welcome.step == .welcome { close() } else { welcome.next() } }
                    .keyboardShortcut(.cancelAction)
            }
            switch welcome.action {
            case .next: Button("Continue") { welcome.next() }.keyboardShortcut(.defaultAction)
            case .startImport: Button("Import") { Task { await welcome.startImport() } }.keyboardShortcut(.defaultAction).disabled(welcome.isBlocked)
            case .stop: Button("Stop", role: .cancel) { welcome.stopImport() }.keyboardShortcut(.cancelAction)
            case .wait: Button("Continue") {}.disabled(true)
            case .finish: Button("Done") { close() }.keyboardShortcut(.defaultAction)
            }
        }
        .padding(20)
    }
}

/// The window itself. The state is made when it opens and forgotten when it closes.
struct WelcomeWindow: View {
    let model: AppModel
    @Environment(\.dismissWindow) private var dismissWindow
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        Group {
            if let welcome = model.welcome {
                WelcomeView(model: model, welcome: welcome) { dismissWindow(id: WelcomeView.id) }
            } else {
                Color.clear.frame(width: 620, height: 600)
            }
        }
        .onAppear {
            if model.openWelcome() == nil {
                // An import sheet is open in the main window: that comes first.
                dismissWindow(id: WelcomeView.id)
                openWindow(id: "main")
            } else {
                model.welcomeDidAppear()
            }
        }
        .onDisappear { model.closeWelcome() }
    }
}
