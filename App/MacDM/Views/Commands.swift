import MacDMModels
import SwiftUI

struct MacDMCommands: Commands {
    let model: AppModel
    @Environment(\.openWindow) private var openWindow

    var body: some Commands {
        CommandGroup(replacing: .newItem) {
            Button("New Download…") { inWindow { model.showAddSheet() } }
                .keyboardShortcut("n")
            Button("Add from Clipboard") { inWindow { model.addFromClipboard() } }
                .keyboardShortcut("v", modifiers: [.command, .shift])
            // WP7 enables this and presents the import sheet (spec/05 section 9).
            Button("Import from HyperDM…") {}
                .disabled(true)
        }

        CommandGroup(after: .pasteboard) {
            Button("Find") { model.isSearchPresented = true }
                .keyboardShortcut("f")
        }

        CommandGroup(before: .sidebar) {
            Picker("Sort By", selection: Binding(get: { model.sort.column }, set: { model.sort = TableSort(column: $0) })) {
                Text("Queue Order").tag(SortColumn?.none)
                ForEach([SortColumn.name, .size, .progress, .speed], id: \.self) { column in
                    Text(TableColumnID.title(column)).tag(SortColumn?.some(column))
                }
                Text("Date Added").tag(SortColumn?.some(.added))
            }
            .pickerStyle(.menu)
            Menu("Columns") {
                ForEach(SortColumn.allCases.filter { $0 != .name }, id: \.self) { column in
                    Toggle(TableColumnID.title(column), isOn: isShown(column))
                }
            }
            Divider()
            ForEach(Array(SidebarItem.library.enumerated()), id: \.element) { index, item in
                Button(item.title) { model.sidebar = item }
                    .keyboardShortcut(KeyEquivalent(Character("\(index + 1)")))
            }
            Divider()
        }

        CommandMenu("Download") {
            DownloadMenuItems(model: model, ids: model.selection, items: model.selectionItems, inMenuBar: true)
        }

        CommandGroup(replacing: .help) {
            Button("MacDM Help") { openWindow(id: "help") }
        }

        #if DEBUG
        CommandMenu("Debug") {
            Button("Load Sample Data") { model.loadSampleData(5_000) }
                .disabled(model.services.sample == nil)
        }
        #endif
    }

    private func inWindow(_ action: () -> Void) {
        openWindow(id: "main")
        action()
    }

    private func isShown(_ column: SortColumn) -> Binding<Bool> {
        Binding {
            switch model.columns[visibility: column.rawValue] {
            case .visible: true
            case .hidden: false
            default: TableColumnID.isDefaultVisible(column)
            }
        } set: { shown in
            model.columns[visibility: column.rawValue] = shown ? .visible : .hidden
        }
    }
}
