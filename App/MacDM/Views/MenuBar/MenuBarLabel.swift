import SwiftUI

struct MenuBarLabel: View {
    let model: AppModel
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        Image(nsImage: MenuBarImage.make(model.desktop?.menuBar ?? MenuBarState()))
            .onAppear {
                let open = openWindow
                model.desktop?.openWindow = { open(id: "main") }
            }
    }
}
