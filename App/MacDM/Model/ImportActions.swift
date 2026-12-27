import Foundation
import MacDMModels

extension AppModel {
    /// One import at a time, or both could add the same download.
    private var isImportOpen: Bool { importSession != nil || browserImport != nil || welcome?.isImporting == true }

    func showImportSheet() {
        guard !isImportOpen else { return }
        detailsID = nil
        importSession = ImportSession(importer: support.importer) { [weak self] in
            await self?.reloadSettingsAfterImport()
        }
    }

    func showBrowserImport() {
        guard !isImportOpen else { return }
        detailsID = nil
        browserImport = BrowserImportSession(importer: support.browserImporter)
    }

    // MARK: Welcome

    /// The state of the welcome window, or nil while an import sheet is open.
    func openWelcome(control: any CaptureControlling = CaptureSettingsServices.control) -> WelcomeModel? {
        guard importSession == nil, browserImport == nil else { return nil }
        if let welcome {
            welcome.reopen()
            return welcome
        }
        let new = WelcomeModel(app: self, control: control)
        welcome = new
        return new
    }

    /// Once: from then on the window comes only when it is asked for.
    func welcomeDidAppear() {
        if !settings.welcomeShown { updateSettings { $0.welcomeShown = true } }
    }

    func closeWelcome() {
        welcome?.close()
        // HyperDM's import goes on, and so does its state.
        if welcome?.isImporting != true { welcome = nil }
    }

    /// Whether to open the welcome window by itself. Asks once for each launch.
    func shouldOfferWelcome() async -> Bool {
        guard !didOfferWelcome else { return false }
        didOfferWelcome = true
        guard support.offersWelcome, let stored = try? await services.settings.load() else { return false }
        return !stored.welcomeShown
    }

    /// The importer writes to the store directly, so the copy held here is out of date.
    func reloadSettingsAfterImport() async {
        if let loaded = try? await services.settings.load() { settings = loaded }
        // Saves, and tells the queue. The offer to import has been taken up.
        updateSettings { $0.welcomeShown = true }
    }
}
