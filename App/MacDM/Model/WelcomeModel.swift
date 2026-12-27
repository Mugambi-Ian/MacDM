import Foundation
import MacDMImport
import MacDMModels
import Observation

/// The first-launch window (spec/14): welcome, import, browser extension, done. Nothing is imported
/// or changed without a click, every step can be passed over, and closing it is always safe.
@Observable @MainActor
final class WelcomeModel {
    enum Step: Int, CaseIterable { case welcome, importing, browserExtension, done }

    /// The button on the right.
    enum Action: Equatable { case next, startImport, stop, wait, finish }

    private(set) var step = Step.welcome
    /// HyperDM, other download managers and torrent apps.
    @ObservationIgnored private(set) lazy var managers = ManagerImportSession(support: app.support) { [weak self, app] in
        await app.reloadSettingsAfterImport()
        if let folder = self?.chosenFolder { app.setDownloadDirectory(folder) }
    }
    var hyperDM: ImportSession? { managers.hyperDM }
    let browsers: BrowserImportSession
    let setup: ExtensionSetupModel
    /// The import was started; the results stay on its step.
    private(set) var didImport = false

    @ObservationIgnored private let app: AppModel
    /// Chosen here, so that settings from HyperDM do not take its place.
    @ObservationIgnored private var chosenFolder: String?
    @ObservationIgnored private var isClosed = false

    init(app: AppModel, control: any CaptureControlling) {
        self.app = app
        browsers = BrowserImportSession(importer: app.support.browserImporter)
        setup = ExtensionSetupModel(app: app, control: control)
    }

    // MARK: Folder

    func chooseFolder(_ path: String) {
        app.setDownloadDirectory(path)
        chosenFolder = app.settings.downloadDirectory
    }

    // MARK: Going through

    /// Looks for what can be imported. Only once the owner has come to that step.
    func prepareImport() async {
        async let apps: Void = managers.load()
        async let others: Void? = browsers.phase == .idle ? browsers.load() : nil
        _ = await (apps, others)
    }

    var isImporting: Bool { managers.isImporting || browsers.phase == .importing }
    /// An import sheet is open in the main window. Both at once could add the same download.
    var isBlocked: Bool { app.importSession != nil || app.browserImport != nil }
    var canImport: Bool { managers.canImport || browsers.canImport }

    var action: Action {
        switch step {
        case .welcome, .browserExtension: .next
        case .importing:
            if browsers.phase == .importing || managers.canStop { .stop }
            else if managers.isImporting { .wait }
            else if canImport { .startImport }
            else { .next }
        case .done: .finish
        }
    }

    /// "Not Now": closes the window from the first step, and passes over an import.
    var canPassOver: Bool { step == .welcome || (step == .importing && action == .startImport) }
    var canGoBack: Bool { step != .welcome && !isImporting }

    func next() {
        guard !isImporting, let following = Step(rawValue: step.rawValue + 1) else { return }
        step = following
    }

    func back() {
        guard canGoBack, let previous = Step(rawValue: step.rawValue - 1) else { return }
        step = previous
    }

    /// The browsers last: their lists say the least about a download that both have.
    func startImport() async {
        guard action == .startImport, !isBlocked else { return }
        didImport = true
        guard await managers.startImport(), !isClosed, !isBlocked, browsers.canImport else { return }
        await browsers.startImport()
    }

    func stopImport() {
        managers.apps.cancel()
        browsers.cancel()
    }

    /// The window has gone. An import from browsers or other apps is undone; one from HyperDM, which cannot be
    /// stopped halfway, finishes, and its result is there when the window is opened again.
    func close() {
        isClosed = true
        managers.close()
        browsers.cancel()
    }

    func reopen() {
        isClosed = false
        managers.reopen()
    }

    // MARK: What was done

    struct Outcome: Identifiable, Equatable {
        enum Kind { case folder, hyperDM, apps, browsers, browserExtension }
        var id: Kind
        var title: String
        var detail: String
        var isDone: Bool
    }

    var outcomes: [Outcome] {
        var result = [Outcome(
            id: .folder, title: String(localized: "Download folder: \(FolderLabel.name(app.settings.downloadDirectory))"),
            detail: String(localized: "Change it in Settings > General."), isDone: true)]
        let place = String(localized: "Choose File > Import from Download Manager at any time.")
        if let hyperDM {
            if case .finished(let report) = hyperDM.phase {
                let count = report.jobs.count { $0.result != .skipped }
                result.append(Outcome(id: .hyperDM, title: String(localized: "Imported from Hyper Download Manager: \(count.formatted())"),
                                      detail: ImportWording.settings(report), isDone: true))
            } else {
                result.append(Outcome(id: .hyperDM, title: String(localized: "Nothing was imported from Hyper Download Manager"),
                                      detail: place, isDone: false))
            }
        }
        if case .finished(let summary) = managers.apps.phase {
            result.append(Outcome(id: .apps, title: String(localized: "Imported from other apps: \(summary.total.formatted())"),
                                  detail: String(localized: "Remove or stop these torrents there before you start them here."), isDone: true))
        } else if !managers.apps.rows.isEmpty {
            result.append(Outcome(id: .apps, title: String(localized: "Nothing was imported from other apps"), detail: place, isDone: false))
        }
        if case .finished(let summary) = browsers.phase {
            result.append(Outcome(id: .browsers, title: String(localized: "Imported from browsers: \(summary.total.formatted())"),
                                  detail: String(localized: "To import again, choose File > Import from Browser. Nothing is added twice."), isDone: true))
        } else {
            result.append(Outcome(id: .browsers, title: String(localized: "Nothing was imported from browsers"),
                                  detail: String(localized: "Choose File > Import from Browser at any time."), isDone: false))
        }
        let names = setup.connectedNames
        result.append(names.isEmpty
            ? Outcome(id: .browserExtension, title: String(localized: "No browser is connected yet"),
                      detail: String(localized: "Choose Help > Set Up Browser Extension, or open Settings > Capture."), isDone: false)
            : Outcome(id: .browserExtension, title: String(localized: "Connected: \(names.formatted(.list(type: .and)))"),
                      detail: String(localized: "File types and sites are in Settings > Capture."), isDone: true))
        return result
    }
}
