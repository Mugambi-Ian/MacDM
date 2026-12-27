import SwiftUI

/// Presents the import sheet on the main window and offers it on first launch.
struct ImportPresentation: ViewModifier {
    @Bindable var model: AppModel

    func body(content: Content) -> some View {
        content
            .sheet(item: $model.importSession) { session in ImportSheet(model: model, session: session) }
            // Only once the list is loaded: the plan leaves out what is already there.
            .task(id: model.isReady) {
                if model.isReady { await model.offerImportIfNeeded() }
            }
    }
}
