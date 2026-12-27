import Foundation
import MacDMModels

extension AppModel {
    func showImportSheet() {
        guard importSession == nil else { return }
        detailsID = nil
        importSession = ImportSession(importer: support.importer) { [weak self] in
            await self?.reloadSettingsAfterImport()
        }
    }

    /// Once per launch, when there is something to import, until the owner says "Don't Ask Again" or an
    /// import succeeds. "Not Now" means the next launch asks again.
    func offerImportIfNeeded() async {
        guard !didOfferImport else { return }
        didOfferImport = true
        guard support.offersImportOnLaunch, await support.importer.isAvailable(),
              let stored = try? await services.settings.load(), stored.offerHyperDMImport else { return }
        showImportSheet()
    }

    func stopOfferingImport() {
        updateSettings { $0.offerHyperDMImport = false }
    }

    /// The importer writes to the store directly, so the copy held here is out of date.
    func reloadSettingsAfterImport() async {
        if let loaded = try? await services.settings.load() { settings = loaded }
        // Saves, and tells the queue.
        stopOfferingImport()
    }
}
