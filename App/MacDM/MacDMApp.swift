import MacDMModels
import SwiftUI

@main
struct MacDMApp: App {
    @NSApplicationDelegateAdaptor private var delegate: AppDelegate
    @State private var model: AppModel

    init() {
        Launch.raiseDescriptorLimit()
        let services = QueueFactory.make()
        if let stack = services.stack { Launch.takeInstanceLock(paths: stack.paths) }
        let model = AppModel(services: services)
        _model = State(initialValue: model)
        AppDelegate.model = model
        // Before launch finishes, so that a notification click that started the app arrives.
        model.installDesktop(.make())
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

        Window("Torrent Info", id: InspectorTab.windowID) {
            InspectorWindow(model: model)
        }
        .defaultSize(width: 760, height: 520)
        .defaultLaunchBehavior(.suppressed)
        // Without a selection it would come back empty at the next launch.
        .restorationBehavior(.disabled)
        .commandsRemoved()

        Window("Welcome to MacDM", id: WelcomeView.id) {
            WelcomeWindow(model: model)
        }
        .windowResizability(.contentSize)
        .defaultPosition(.center)
        .defaultLaunchBehavior(.suppressed)
        .restorationBehavior(.disabled)
        .commandsRemoved()

        Window("Set Up Browser Extension", id: ExtensionSetupWindow.id) {
            ExtensionSetupWindow(setup: ExtensionSetupModel(app: model, control: CaptureSettingsServices.control))
        }
        .windowResizability(.contentSize)
        .defaultPosition(.center)
        .defaultLaunchBehavior(.suppressed)
        .restorationBehavior(.disabled)
        .commandsRemoved()

        Window("MacDM Help", id: "help") {
            HelpView()
        }
        .defaultSize(width: 520, height: 560)
        .commandsRemoved()

        SwiftUI.Settings {
            SettingsView(model: model)
        }

        MenuBarExtra(isInserted: model.setting(\.showMenuBarItem)) {
            MenuBarContent(model: model)
        } label: {
            MenuBarLabel(model: model)
        }
        .menuBarExtraStyle(.window)
    }
}
