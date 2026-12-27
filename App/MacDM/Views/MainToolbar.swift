import MacDMModels
import SwiftUI

struct MainToolbar: CustomizableToolbarContent {
    let model: AppModel

    var body: some CustomizableToolbarContent {
        ToolbarItem(id: "add", placement: .primaryAction) {
            button("Add", "plus") { model.showAddSheet() }
        }
        ToolbarItem(id: "pause", placement: .primaryAction) {
            button("Pause", "pause.fill") { model.toolbarPause() }
                .disabled(!model.selection.isEmpty && !JobAction.pause.isEnabled(for: model.selectionItems))
                .help("Pause the selected downloads, or all of them")
        }
        ToolbarItem(id: "resume", placement: .primaryAction) {
            button("Resume", "play.fill") { model.toolbarResume() }
                .disabled(!model.selection.isEmpty && !JobAction.resume.isEnabled(for: model.selectionItems))
                .help("Resume the selected downloads, or all of them")
        }
        ToolbarItem(id: "remove", placement: .primaryAction) {
            button("Remove", "trash") { model.requestRemove(model.selection) }
                .disabled(model.selection.isEmpty)
        }
        ToolbarItem(id: "showInFinder", placement: .primaryAction) {
            button("Show in Finder", "folder") { model.perform(.showInFinder, on: model.selection) }
                .disabled(model.selection.isEmpty)
        }
        .defaultCustomization(.hidden)
        ToolbarItem(id: "getInfo", placement: .primaryAction) {
            button("Get Info", "info.circle") { model.perform(.getInfo, on: model.selection) }
                .disabled(model.selection.count != 1)
        }
        .defaultCustomization(.hidden)
        ToolbarSpacer(.flexible)
        ToolbarItem(id: "listStyle", placement: .primaryAction) {
            Picker("Show As", selection: Binding(get: { model.listStyle }, set: { model.listStyle = $0 })) {
                ForEach(ListStyle.allCases, id: \.self) { style in
                    // A segment is read by its picture's name unless it is told otherwise.
                    style.image.accessibilityLabel(style.title).help(style.title).tag(style)
                }
            }
            .pickerStyle(.segmented)
            .help("Show the downloads as a list, or under the folders they are saved in")
        }
        ToolbarItem(id: "limit", placement: .primaryAction) {
            Menu {
                LimitChoices(model: model)
            } label: {
                Label("Limit Speed", systemImage: model.settings.limitEnabled ? "tortoise.fill" : "tortoise")
            } primaryAction: {
                model.toggleLimit()
            }
            .help("Limit the download speed. Hold for more choices.")
            .accessibilityLabel("Limit Speed")
            .accessibilityValue(model.settings.limitEnabled ? Text("On") : Text("Off"))
        }
    }

    private func button(_ title: LocalizedStringKey, _ symbol: String, action: @escaping () -> Void) -> some View {
        Button(action: action) { Label(title, systemImage: symbol) }
            .help(title)
    }
}

struct LimitChoices: View {
    let model: AppModel

    static let presets: [Int64] = [500_000, 1_000_000, 5_000_000]

    var body: some View {
        Toggle("No Limit", isOn: Binding(get: { !model.settings.limitEnabled }, set: { _ in model.setGlobalLimit(nil) }))
        ForEach(Self.presets, id: \.self) { limit in
            Toggle(Format.speed(Double(limit)), isOn: Binding(
                get: { model.settings.limitEnabled && model.settings.globalLimit == limit },
                set: { _ in model.setGlobalLimit(limit) }))
        }
    }
}

extension ListStyle {
    /// The tree's picture is MacDM's own: a branch with what hangs from it. The system has none
    /// that is told from the list's at a glance.
    var image: Image {
        switch self {
        case .list: Image(systemName: "list.bullet")
        case .tree: Image("TreeView")
        }
    }
}
