import SwiftUI

/// Presents the import sheet on the main window and offers it on first launch.
struct ImportPresentation: ViewModifier {
    @Bindable var model: AppModel

    func body(content: Content) -> some View {
        content
            .sheet(item: $model.importSession) { session in ImportSheet(model: model, session: session) }
            .task { await model.offerImportIfNeeded() }
    }
}
