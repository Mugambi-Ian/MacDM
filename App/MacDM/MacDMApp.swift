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
    }

    var body: some Scene {
        Window("MacDM", id: "main") {
            MainWindow(model: model)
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
            // The Settings tabs (spec/05 section 10) go here.
            ContentUnavailableView("Settings", systemImage: "gearshape",
                                   description: Text("Settings are not available yet."))
                .frame(width: 420, height: 220)
        }

        // The menu bar extra (spec/06) goes here.
    }
}
