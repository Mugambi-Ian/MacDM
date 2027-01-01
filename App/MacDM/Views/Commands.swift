import MacDMModels
import SwiftUI

struct MacDMCommands: Commands {
    let model: AppModel
    @Environment(\.openWindow) private var openWindow

    var body: some Commands {
        // The menus exist whatever is on screen, so the window can be opened again with the menu
        // bar item hidden and the window closed.
        let open = openWindow
        model.desktop?.openWindow = { open(id: "main") }
        model.openInspector = { open(id: InspectorTab.windowID) }
        return commands
    }

    @CommandsBuilder private var commands: some Commands {
        CommandGroup(after: .appInfo) {
            Button("Check for Updates…") { inWindow { model.desktop?.checkForUpdates() } }
        }

        CommandGroup(replacing: .newItem) {
            Button("New Download…") { inWindow { model.showAddSheet() } }
                .keyboardShortcut("n")
            Button("Add from Clipboard") { inWindow { model.addFromClipboard() } }
                .keyboardShortcut("v", modifiers: [.command, .shift])
            Button("Open Torrent File…") { inWindow { model.isChoosingTorrent = true } }
                .keyboardShortcut("o")
            Button("Create Torrent…") { inWindow { model.showCreateTorrent() } }
            Button("New Folder…") { inWindow { if let folder = model.folderForNewFolder { model.askForNewFolder(in: folder) } } }
                .keyboardShortcut("n", modifiers: [.command, .shift])
                .disabled(model.folderForNewFolder == nil)
            AddFeedButton(model: model.feeds) { openWindow(id: "main") }
            Button("Import from Download Manager…") { inWindow { model.showImportSheet() } }
            Button("Import from Browser…") { inWindow { model.showBrowserImport() } }
        }

        CommandGroup(after: .pasteboard) {
            Button("Find") { model.isSearchPresented = true }
                .keyboardShortcut("f")
        }

        CommandGroup(before: .sidebar) {
            Picker("Show As", selection: Binding(get: { model.listStyle }, set: { model.listStyle = $0 })) {
                ForEach(ListStyle.allCases, id: \.self) { Text($0.title).tag($0) }
            }
            .pickerStyle(.inline)
            Button("Expand All Folders") { model.expandAll() }
                .disabled(model.listStyle != .tree)
            Button("Collapse All Folders") { model.collapseAll() }
                .disabled(model.listStyle != .tree)
            Divider()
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
            ForEach(Array(SidebarItem.filters.enumerated()), id: \.element) { index, item in
                Button(SidebarItem.torrentGroup.contains(item) && item != .torrents
                       ? String(localized: "Torrents: \(item.title)") : item.title) { model.sidebar = item }
                    .keyboardShortcut(index < 9 ? KeyboardShortcut(KeyEquivalent(Character("\(index + 1)"))) : nil)
            }
            Divider()
        }

        CommandMenu("Download") {
            DownloadMenuItems(model: model, ids: model.selection, items: model.selectionItems, inMenuBar: true)
        }

        CommandGroup(replacing: .help) {
            Button("MacDM Help") { openWindow(id: "help") }
            Divider()
            Button("Welcome to MacDM…") { openWindow(id: WelcomeView.id) }
            Button("Set Up Browser Extension…") { openWindow(id: ExtensionSetupWindow.id) }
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
