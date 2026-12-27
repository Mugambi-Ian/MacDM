import SwiftUI

@main
struct MacDMApp: App {
    var body: some Scene {
        Window("MacDM", id: "main") {
            MainWindow()
        }
        .defaultSize(width: 1000, height: 620)
    }
}
