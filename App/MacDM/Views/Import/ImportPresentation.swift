import SwiftUI

/// Presents the import sheets on the main window, and opens the welcome window on the first launch.
struct ImportPresentation: ViewModifier {
    @Bindable var model: AppModel
    @Environment(\.openWindow) private var openWindow

    func body(content: Content) -> some View {
        content
            .sheet(item: $model.importSession) { session in ManagerImportSheet(model: model, session: session) }
            .background {
                // A sheet of its own: two on one view get in each other's way.
                Color.clear.sheet(item: $model.browserImport) { session in BrowserImportSheet(model: model, session: session) }
            }
            // Only once the list is loaded: what is already there is left out.
            .task(id: model.isReady) {
                if model.isReady, await model.shouldOfferWelcome() { openWindow(id: WelcomeView.id) }
            }
    }
}
