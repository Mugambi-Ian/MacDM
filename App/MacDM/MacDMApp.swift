import MacDMModels
import SwiftUI

@main
struct MacDMApp: App {
    @NSApplicationDelegateAdaptor private var delegate: AppDelegate
    @State private var model: AppModel

    init() {
        let model = AppModel()
        _model = State(initialValue: model)
        AppDelegate.model = model
        // Notes whether this is the first launch before anything can write the settings.
        _ = model.support
    }

    var body: some Scene {
        Window("MacDM", id: "main") {
            MainWindow(model: model)
                .modifier(ImportPresentation(model: model))
        }
        .defaultSize(width: 1000, height: 620)
        .commands {
            SidebarCommands()
            ToolbarCommands()
            MacDMCommands(model: model)
        }

        Window("MacDM Help", id: "help") {
            HelpView()
        }
        .defaultSize(width: 520, height: 560)
        .commandsRemoved()

        SwiftUI.Settings {
            SettingsView(model: model)
        }

        // The menu bar extra (spec/06) goes here.
    }
}
