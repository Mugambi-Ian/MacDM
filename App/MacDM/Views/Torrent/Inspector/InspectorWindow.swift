import MacDMModels
import SwiftUI

enum InspectorTab: String, CaseIterable, Identifiable {
    case general, trackers, peers, files, pieces, options, speed

    var id: String { rawValue }
    static let storageKey = "torrentInspectorTab"
    static let windowID = "torrentInspector"

    var title: String {
        switch self {
        case .general: String(localized: "General")
        case .trackers: String(localized: "Trackers")
        case .peers: String(localized: "Peers")
        case .files: String(localized: "Files")
        case .pieces: String(localized: "Pieces")
        case .options: String(localized: "Options")
        case .speed: String(localized: "Speed")
        }
    }

    /// The tab `step` places on, round the ends.
    func neighbour(_ step: Int) -> InspectorTab {
        let all = Self.allCases
        let index = all.firstIndex(of: self) ?? 0
        return all[((index + step) % all.count + all.count) % all.count]
    }
}

/// One window that follows the selection of the main window (spec/13 section 20.18).
struct InspectorWindow: View {
    @State private var inspector: InspectorModel
    @AppStorage(InspectorTab.storageKey) private var tab = InspectorTab.general
    @Environment(\.undoManager) private var undoManager

    init(model: AppModel) {
        _inspector = State(initialValue: InspectorModel(app: model))
    }

    var body: some View {
        InspectorContent(inspector: inspector, tab: $tab)
            .frame(minWidth: 560, minHeight: 360)
            // Polls only while there is a window to show it in.
            .task(id: inspector.target) {
                while !Task.isCancelled {
                    await inspector.refresh()
                    try? await Task.sleep(for: .seconds(1))
                }
            }
            .onAppear { inspector.undoManager = undoManager }
            .onChange(of: undoManager) { inspector.undoManager = undoManager }
            .onChange(of: inspector.job) { inspector.jobDidChange() }
            .navigationTitle(inspector.job?.name ?? String(localized: "Torrent Info"))
    }
}

struct InspectorContent: View {
    let inspector: InspectorModel
    @Binding var tab: InspectorTab

    var body: some View {
        switch inspector.target {
        case .nothing:
            ContentUnavailableView("No Torrent Selected", systemImage: "point.3.connected.trianglepath.dotted",
                                   description: Text("Select a torrent in the MacDM window"))
        case .several(let count):
            ContentUnavailableView("\(count) Downloads Selected", systemImage: "square.stack",
                                   description: Text("Select one torrent to see it here"))
        case .other:
            ContentUnavailableView("Not a Torrent", systemImage: "doc",
                                   description: Text("This window shows torrents. Get Info on other downloads is in the MacDM window."))
        case .torrent:
            VStack(spacing: 0) {
                Picker("Section", selection: $tab) {
                    ForEach(InspectorTab.allCases) { Text($0.title).tag($0) }
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .accessibilityLabel("Section")
                .padding(10)
                .background { tabShortcuts }
                Divider()
                page.frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
    }

    /// Command-Shift-[ and ], as in other windows with tabs.
    private var tabShortcuts: some View {
        Group {
            Button("Previous Section") { tab = tab.neighbour(-1) }.keyboardShortcut("[", modifiers: [.command, .shift])
            Button("Next Section") { tab = tab.neighbour(1) }.keyboardShortcut("]", modifiers: [.command, .shift])
        }
        .opacity(0)
        .accessibilityHidden(true)
    }

    @ViewBuilder private var page: some View {
        switch tab {
        case .general: InspectorGeneralTab(inspector: inspector)
        case .trackers: InspectorTrackersTab(inspector: inspector)
        case .peers: InspectorPeersTab(inspector: inspector)
        case .files: InspectorFilesTab(inspector: inspector)
        case .pieces: InspectorPiecesTab(inspector: inspector)
        case .options: InspectorOptionsTab(inspector: inspector)
        case .speed: InspectorSpeedTab(inspector: inspector)
        }
    }
}
