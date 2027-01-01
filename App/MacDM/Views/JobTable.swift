import MacDMModels
import SwiftUI
import UniformTypeIdentifiers

/// Only tells the table which header is sorted; the model does the sorting.
struct ColumnSort: SortComparator {
    var column: SortColumn
    var order: SortOrder = .forward

    func compare(_ lhs: ListEntry, _ rhs: ListEntry) -> ComparisonResult {
        guard case .job(let lhs) = lhs, case .job(let rhs) = rhs else { return .orderedSame }
        return MainActor.assumeIsolated { TableSort.compare(lhs.row, rhs.row, by: column) }
    }
}

/// The columns as the View menu and the persisted customisation know them.
enum TableColumnID {
    static let storageKey = "tableColumns"

    static func isDefaultVisible(_ column: SortColumn) -> Bool {
        ![.connections, .added, .category, .host, .priority, .seeds, .peers, .ratio, .uploaded, .uploadSpeed,
          .downloadLimit, .tracker, .completedOn, .availability, .uploadLimit].contains(column)
    }

    static func title(_ column: SortColumn) -> String {
        switch column {
        case .name: String(localized: "Name")
        case .size: String(localized: "Size")
        case .progress: String(localized: "Progress")
        case .speed: String(localized: "Speed")
        case .timeLeft: String(localized: "Time Left")
        case .connections: String(localized: "Connections")
        case .added: String(localized: "Added")
        case .category: String(localized: "Category")
        case .host: String(localized: "Host")
        case .priority: String(localized: "Priority")
        case .seeds: String(localized: "Seeds")
        case .peers: String(localized: "Peers")
        case .ratio: String(localized: "Ratio")
        case .uploaded: String(localized: "Uploaded")
        case .uploadSpeed: String(localized: "Upload Speed")
        case .downloadLimit: String(localized: "Download Limit")
        case .availability: String(localized: "Availability")
        case .uploadLimit: String(localized: "Upload Limit")
        case .tracker: String(localized: "Tracker")
        case .completedOn: String(localized: "Completed On")
        }
    }
}

struct JobTable: View {
    @Bindable var model: AppModel
    @FocusState private var focused: Bool

    private var sortOrder: Binding<[ColumnSort]> {
        Binding {
            model.sort.column.map { [ColumnSort(column: $0, order: model.sort.ascending ? .forward : .reverse)] } ?? []
        } set: { new in
            model.sort = new.first.map { TableSort(column: $0.column, ascending: $0.order == .forward) } ?? .queueOrder
        }
    }

    var body: some View {
        table
            // Stripes behind "No Downloads" make it hard to read.
            .alternatingRowBackgrounds(model.visible.isEmpty ? .disabled : .enabled)
            .controlSize(model.settings.compactRows ? .small : .regular)
            .focused($focused)
            .onChange(of: focused) { model.isTableFocused = focused }
            .contextMenu(forSelectionType: Job.ID.self) { ids in
                // A folder of the tree stands for the downloads in it.
                let jobs = model.jobIDs(in: ids)
                if ids.count == 1, let folder = model.folderRows(in: ids).first {
                    Button("New Folder…") { model.askForNewFolder(in: folder.path) }
                    Button("Rename Folder…") { model.askToRenameFolder(folder.path) }
                    Button("Show Folder in Finder") { model.showFolder(folder.path) }
                    Divider()
                }
                if jobs.isEmpty {
                    Button("New Download…") { model.showAddSheet() }
                    Button("Add from Clipboard") { model.addFromClipboard() }
                } else {
                    DownloadMenuItems(model: model, ids: jobs, items: model.items(for: jobs), inMenuBar: false)
                }
            } primaryAction: { ids in
                model.activateRows(ids)
            }
            .onKeyPress(.return) {
                guard !model.tableSelection.isEmpty else { return .ignored }
                model.activateRows(model.tableSelection)
                return .handled
            }
            .onKeyPress(.space) {
                guard !model.selection.isEmpty else { return .ignored }
                model.preview(model.selection)
                return .handled
            }
            .onDeleteCommand { if !model.selection.isEmpty { model.requestRemove(model.selection) } }
            .onPasteCommand(of: LinkInput.pasteTypes) { providers in
                Task { model.receive(await LinkInput.urls(from: providers), origin: .manual) }
            }
            .onDrop(of: LinkInput.dropTypes, isTargeted: nil, perform: drop)
            .overlay { emptyState }
            .overlay(alignment: .topTrailing) {
                // The popover's anchor when the row is off screen.
                Color.clear.frame(width: 1, height: 1)
                    .popover(isPresented: detailsBinding, arrowEdge: .bottom) { details }
            }
            .accessibilityLabel("Downloads")
            .accessibilityIdentifier("jobTable")
    }

    private var table: some View {
        Table(of: ListEntry.self, selection: $model.tableSelection, sortOrder: sortOrder, columnCustomization: $model.columns) {
            TableColumn(TableColumnID.title(.name), sortUsing: ColumnSort(column: .name)) { entry in
                EntryCell(entry) { box in NameCell(box: box, model: model) } folder: { FolderNameCell(folder: $0, compact: model.settings.compactRows) }
            }
            .width(min: 140, ideal: 200)
            .customizationID(SortColumn.name.rawValue)
            .disabledCustomizationBehavior(.visibility)

            TableColumn(TableColumnID.title(.size), sortUsing: ColumnSort(column: .size)) { entry in
                EntryCell(entry) { box in TextCell(box: box) { Format.size($0) } } folder: { FolderTextCell(folder: $0) { $0.all.isEmpty ? "—" : Format.bytes($0.totalBytes) } }
            }
            .width(min: 142, ideal: 142)
            .customizationID(SortColumn.size.rawValue)

            TableColumn(TableColumnID.title(.progress), sortUsing: ColumnSort(column: .progress)) { entry in
                EntryCell(entry) { box in ProgressCell(box: box) } folder: { FolderTextCell(folder: $0) { $0.countText } }
            }
            .width(min: 124, ideal: 124)
            .customizationID(SortColumn.progress.rawValue)

            TableColumn(TableColumnID.title(.speed), sortUsing: ColumnSort(column: .speed)) { entry in
                EntryCell(entry) { box in SpeedCell(box: box) } folder: { FolderTextCell(folder: $0) { $0.bytesPerSecond > 0 ? Format.speed($0.bytesPerSecond) : "" } }
            }
            .width(min: 78, ideal: 78)
            .customizationID(SortColumn.speed.rawValue)

            TableColumn(TableColumnID.title(.timeLeft), sortUsing: ColumnSort(column: .timeLeft)) { entry in
                EntryCell(entry) { box in TextCell(box: box) { $0.shownTimeLeftText } } folder: { FolderTextCell(folder: $0) { $0.timeLeft.map(Format.timeLeft) ?? "" } }
            }
            // Wide enough for what a folder says: "11 hrs, 18 min".
            .width(min: 86, ideal: 146)
            .customizationID(SortColumn.timeLeft.rawValue)

            TableColumn(TableColumnID.title(.connections), sortUsing: ColumnSort(column: .connections)) { entry in
                EntryCell(entry) { box in TextCell(box: box, text: Self.connections) }
            }
            .width(min: 50, ideal: 90)
            .customizationID(SortColumn.connections.rawValue)
            .defaultVisibility(.hidden)

            TableColumn(TableColumnID.title(.added), sortUsing: ColumnSort(column: .added)) { entry in
                EntryCell(entry) { box in AddedCell(box: box) }
            }
            .width(min: 76, ideal: 78)
            .customizationID(SortColumn.added.rawValue)
            .defaultVisibility(.hidden)

            // A table takes ten columns; a group counts as one.
            Group {
                TableColumn(TableColumnID.title(.category), sortUsing: ColumnSort(column: .category)) { entry in
                    EntryCell(entry) { box in TextCell(box: box) { $0.job.category.title } }
                }
                .width(min: 60, ideal: 90)
                .customizationID(SortColumn.category.rawValue)
                .defaultVisibility(.hidden)

                TableColumn(TableColumnID.title(.host), sortUsing: ColumnSort(column: .host)) { entry in
                    EntryCell(entry) { box in TextCell(box: box) { $0.job.host ?? Format.none } }
                }
                .width(min: 80, ideal: 140)
                .customizationID(SortColumn.host.rawValue)
                .defaultVisibility(.hidden)

                TableColumn(TableColumnID.title(.priority), sortUsing: ColumnSort(column: .priority)) { entry in
                    EntryCell(entry) { box in TextCell(box: box) { Format.priority($0.job.priority) } }
                }
                .width(min: 50, ideal: 70)
                .customizationID(SortColumn.priority.rawValue)
                .defaultVisibility(.hidden)
            }

            Group {
                TableColumn(TableColumnID.title(.seeds), sortUsing: ColumnSort(column: .seeds)) { entry in
                    EntryCell(entry) { box in TextCell(box: box) { $0.torrent.map { $0.seedsConnected.formatted() } ?? Format.none } }
                }
                .width(min: 40, ideal: 60)
                .customizationID(SortColumn.seeds.rawValue)
                .defaultVisibility(.hidden)

                TableColumn(TableColumnID.title(.peers), sortUsing: ColumnSort(column: .peers)) { entry in
                    EntryCell(entry) { box in TextCell(box: box) { Format.peers($0.torrent) } }
                }
                .width(min: 50, ideal: 80)
                .customizationID(SortColumn.peers.rawValue)
                .defaultVisibility(.hidden)

                TableColumn(TableColumnID.title(.ratio), sortUsing: ColumnSort(column: .ratio)) { entry in
                    EntryCell(entry) { box in TextCell(box: box) { Format.ratio($0.ratio) } }
                }
                .width(min: 40, ideal: 60)
                .customizationID(SortColumn.ratio.rawValue)
                .defaultVisibility(.hidden)

                TableColumn(TableColumnID.title(.uploaded), sortUsing: ColumnSort(column: .uploaded)) { entry in
                    EntryCell(entry) { box in TextCell(box: box) { $0.uploaded.map(Format.bytes) ?? Format.none } }
                }
                .width(min: 60, ideal: 90)
                .customizationID(SortColumn.uploaded.rawValue)
                .defaultVisibility(.hidden)

                TableColumn(TableColumnID.title(.uploadSpeed), sortUsing: ColumnSort(column: .uploadSpeed)) { entry in
                    EntryCell(entry) { box in TextCell(box: box) { Format.speed($0.uploadSpeed) } }
                }
                .width(min: 60, ideal: 90)
                .customizationID(SortColumn.uploadSpeed.rawValue)
                .defaultVisibility(.hidden)
            }

            Group {
                TableColumn(TableColumnID.title(.downloadLimit), sortUsing: ColumnSort(column: .downloadLimit)) { entry in
                    EntryCell(entry) { box in TextCell(box: box) { $0.job.speedLimit.map { Format.speed(Double($0)) } ?? Format.none } }
                }
                .width(min: 60, ideal: 100)
                .customizationID(SortColumn.downloadLimit.rawValue)
                .defaultVisibility(.hidden)

                TableColumn(TableColumnID.title(.tracker), sortUsing: ColumnSort(column: .tracker)) { entry in
                    EntryCell(entry) { box in TextCell(box: box) { $0.trackerHost ?? Format.none } }
                }
                .width(min: 80, ideal: 140)
                .customizationID(SortColumn.tracker.rawValue)
                .defaultVisibility(.hidden)

                TableColumn(TableColumnID.title(.completedOn), sortUsing: ColumnSort(column: .completedOn)) { entry in
                    EntryCell(entry) { box in TextCell(box: box) { $0.job.completedAt.map { $0.formatted(date: .abbreviated, time: .shortened) } ?? Format.none } }
                }
                .width(min: 80, ideal: 150)
                .customizationID(SortColumn.completedOn.rawValue)
                .defaultVisibility(.hidden)

                TableColumn(TableColumnID.title(.availability), sortUsing: ColumnSort(column: .availability)) { entry in
                    EntryCell(entry) { box in TextCell(box: box) { Format.ratio($0.availability) } }
                }
                .width(min: 50, ideal: 80)
                .customizationID(SortColumn.availability.rawValue)
                .defaultVisibility(.hidden)

                TableColumn(TableColumnID.title(.uploadLimit), sortUsing: ColumnSort(column: .uploadLimit)) { entry in
                    EntryCell(entry) { box in TextCell(box: box) { $0.uploadLimit.map { Format.speed(Double($0)) } ?? Format.none } }
                }
                .width(min: 60, ideal: 90)
                .customizationID(SortColumn.uploadLimit.rawValue)
                .defaultVisibility(.hidden)
            }
        } rows: {
            // One of the two is empty.
            ForEach(model.listStyle == .list ? model.visible : []) { (box: RowBox) in
                TableRow(ListEntry.job(box)).itemProvider { Self.itemProvider(for: box.row.job) }
            }
            .onInsert(of: [.macdmJob]) { index, providers in
                reorder(providers, at: index)
            }
            ForEach(model.tree) { FolderRows(folder: $0, model: model) }
        }
    }

    private static func connections(_ row: JobRow) -> String {
        if let torrent = row.torrent { return torrent.peersConnected.formatted() }
        guard let active = row.connections else { return Format.none }
        if let target = row.progress?.connectionsTarget, target > active {
            return String(localized: "\(active) of \(target)")
        }
        return active.formatted()
    }

    // MARK: Drag and drop

    /// Completed rows carry their file, so they can be dragged out; every row carries its id for reordering.
    static func itemProvider(for job: Job) -> NSItemProvider {
        let provider: NSItemProvider
        if job.status == .completed, let path = job.finalPath, FileManager.default.fileExists(atPath: path) {
            provider = NSItemProvider(object: URL(filePath: path) as NSURL)
            provider.suggestedName = job.name
        } else {
            provider = NSItemProvider()
        }
        let id = Data(job.id.uuidString.utf8)
        provider.registerDataRepresentation(forTypeIdentifier: UTType.macdmJob.identifier, visibility: .ownProcess) { done in
            done(id, nil)
            return nil
        }
        return provider
    }

    private func reorder(_ providers: [NSItemProvider], at index: Int) {
        guard model.sort.column == nil, model.listStyle == .list else { return }
        Task {
            var ids: [Job.ID] = []
            for provider in providers {
                if let id = await Self.jobID(provider) { ids.append(id) }
            }
            model.drop(ids, at: index)
        }
    }

    private static func jobID(_ provider: NSItemProvider) async -> Job.ID? {
        await withCheckedContinuation { continuation in
            _ = provider.loadDataRepresentation(forTypeIdentifier: UTType.macdmJob.identifier) { data, _ in
                continuation.resume(returning: data.flatMap { UUID(uuidString: String(decoding: $0, as: UTF8.self)) })
            }
        }
    }

    private func drop(_ providers: [NSItemProvider]) -> Bool {
        // A row of this table dropped back on it is not a new download.
        guard !providers.contains(where: { $0.hasItemConformingToTypeIdentifier(UTType.macdmJob.identifier) }) else {
            return false
        }
        let immediately = NSEvent.modifierFlags.contains(.option)
        Task {
            let urls = await LinkInput.urls(from: providers)
            model.receive(urls, origin: .dragDrop, immediately: immediately)
        }
        return true
    }

    // MARK: Empty and details

    @ViewBuilder private var emptyState: some View {
        if model.visible.isEmpty, model.tree.isEmpty {
            if !model.searchText.trimmingCharacters(in: .whitespaces).isEmpty {
                ContentUnavailableView.search(text: model.searchText)
            } else if model.sidebar == .failed {
                ContentUnavailableView("Nothing Failed", systemImage: "checkmark.circle")
            } else if model.sidebar == .deleted {
                ContentUnavailableView("Nothing Deleted", systemImage: "trash",
                                       description: Text("Downloads whose file is no longer where it was saved are listed here"))
            } else if model.sidebar == .seeding {
                ContentUnavailableView("Nothing Is Seeding", systemImage: "arrow.up.circle")
            } else if model.sidebar == .torrentsFailed {
                ContentUnavailableView("Nothing Failed", systemImage: "checkmark.circle")
            } else if SidebarItem.torrentGroup.contains(model.sidebar) {
                ContentUnavailableView("No Torrents", systemImage: SidebarItem.torrents.symbol,
                                       description: Text("Paste a magnet link or drag a torrent file here"))
            } else {
                ContentUnavailableView("No Downloads", systemImage: "arrow.down.circle",
                                       description: Text("Paste a link, drag one here, or click +"))
            }
        }
    }

    private var detailsBinding: Binding<Bool> {
        Binding(get: { model.detailsID != nil && !model.detailsAnchoredToRow },
                set: { if !$0 && !model.detailsAnchoredToRow { model.detailsID = nil } })
    }

    @ViewBuilder private var details: some View {
        if let id = model.detailsID, let box = model.boxes[id] {
            DetailsView(model: model, box: box).id(id)
        }
    }
}

/// A folder of the tree with the folders and downloads in it, as rows that open and close.
struct FolderRows: TableRowContent {
    let folder: FolderBox
    let model: AppModel

    var tableRowBody: some TableRowContent<ListEntry> {
        DisclosureTableRow(ListEntry.folder(folder), isExpanded: Binding(
            get: { model.isExpanded(folder) }, set: { model.setExpanded($0, folder) })) {
            ForEach(folder.folders) { FolderRows(folder: $0, model: model) }
            ForEach(folder.jobs) { box in
                TableRow(ListEntry.job(box)).itemProvider { JobTable.itemProvider(for: box.row.job) }
            }
        }
        // Rows dropped on a folder are moved into it.
        .dropDestination(for: DraggedJob.self) { dragged in
            let (model, path) = (model, folder.path)
            Task { await model.move(dragged.map(\.id), into: path) }
        }
    }
}

/// A row of the table on its way to a folder of the tree. Carries what `JobTable.itemProvider` gives.
struct DraggedJob: Transferable {
    let id: Job.ID

    static var transferRepresentation: some TransferRepresentation {
        DataRepresentation(importedContentType: .macdmJob) { data in
            guard let id = UUID(uuidString: String(decoding: data, as: UTF8.self)) else { throw CocoaError(.fileReadCorruptFile) }
            return DraggedJob(id: id)
        }
    }
}
