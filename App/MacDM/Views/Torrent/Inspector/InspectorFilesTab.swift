import SwiftUI

struct InspectorFilesTab: View {
    @Bindable var inspector: InspectorModel
    @FocusState private var isRenaming: Bool

    var body: some View {
        VStack(spacing: 0) {
            // One file needs no search.
            if inspector.files.files.count > 1 {
                TextField("Search Files", text: $inspector.fileSearch, prompt: Text("Search Files"))
                    .textFieldStyle(.roundedBorder)
                    .accessibilityIdentifier("inspector.files.search")
                    .padding(8)
            }
            table
                .overlay {
                    if inspector.files.roots.isEmpty {
                        ContentUnavailableView("The Files Are Not Known Yet", systemImage: "doc.questionmark")
                    } else if inspector.shownFiles.isEmpty {
                        ContentUnavailableView.search(text: inspector.fileSearch)
                    }
                }
            Divider()
            HStack {
                Text("\(inspector.files.selectedCount) of \(inspector.files.files.count) files, \(Format.bytes(inspector.files.selectedBytes))")
                    .monospacedDigit()
                    .foregroundStyle(.secondary)
                Spacer()
                Button("Rename…") { inspector.beginRenaming(inspector.fileSelection) }
                    .disabled(!inspector.canRename(inspector.fileSelection))
                Button("Open") { inspector.openFiles(inspector.fileSelection) }
                    .disabled(!inspector.canReveal(inspector.fileSelection))
                Button("Reveal in Finder") { inspector.revealFiles(inspector.fileSelection) }
                    .disabled(!inspector.canReveal(inspector.fileSelection))
            }
            .padding(8)
        }
        .accessibilityIdentifier("inspector.files")
    }

    private var table: some View {
        let editable = inspector.canChooseFiles
        return Table(of: FileNode.self, selection: $inspector.fileSelection) {
            TableColumn("Name") { node in
                HStack(spacing: 6) {
                    Toggle(isOn: Binding(get: { node.mark == .all },
                                         set: { inspector.setWanted($0, [node.id]) })) { Text(node.name) }
                        .toggleStyle(.checkbox)
                        .labelsHidden()
                        .disabled(!editable)
                        .opacity(node.mark == .some ? 0.6 : 1)
                        .accessibilityLabel(String(localized: "Download \(node.name)"))
                        .accessibilityValue(Self.spoken(node.mark))
                    Image(systemName: node.children == nil ? "doc" : "folder")
                        .foregroundStyle(.secondary)
                        .accessibilityHidden(true)
                    if inspector.renamedFile == node.id {
                        TextField("Name", text: $inspector.newFileName)
                            .labelsHidden()
                            .accessibilityLabel("New name of \(node.name)")
                            .focused($isRenaming)
                            .onAppear { isRenaming = true }
                            .onSubmit { Task { await inspector.commitFileName() } }
                            .onExitCommand { inspector.renamedFile = nil }
                            .onChange(of: isRenaming) { if !isRenaming { inspector.renamedFile = nil } }
                    } else {
                        Text(node.name)
                            .lineLimit(1)
                            .truncationMode(.middle)
                            .help(inspector.files.path(node))
                            .foregroundStyle(node.mark == .none ? .secondary : .primary)
                    }
                }
            }
            .width(min: 200, ideal: 320)
            TableColumn("Size") { node in Text(Format.bytes(node.length)).monospacedDigit() }
                .width(min: 60, ideal: 80)
            TableColumn("Progress") { node in FileProgressCell(node: node) }
                .width(min: 90, ideal: 130)
            TableColumn("Priority") { node in
                Menu {
                    priorityChoices([node.id], current: node.priority)
                } label: {
                    Text(node.priority.map(Format.priority) ?? String(localized: "Mixed"))
                }
                .menuStyle(.borderlessButton)
                .disabled(!editable || node.mark == .none)
                .accessibilityLabel("Priority of \(node.name)")
            }
            .width(min: 70, ideal: 90)
        } rows: {
            OutlineGroup(inspector.shownFiles, children: \.children) { TableRow($0) }
        }
        .contextMenu(forSelectionType: String.self) { ids in
            Button("Download") { inspector.setWanted(true, ids) }
                .disabled(!editable || ids.isEmpty)
            Button("Don't Download") { inspector.setWanted(false, ids) }
                .disabled(!editable || ids.isEmpty)
            Menu("Priority") { priorityChoices(ids, current: nil) }
                .disabled(!editable || ids.isEmpty)
            Button("Rename…") { inspector.beginRenaming(ids) }
                .disabled(!inspector.canRename(ids))
            Divider()
            Button("Open") { inspector.openFiles(ids) }
                .disabled(!inspector.canReveal(ids))
            Button("Reveal in Finder") { inspector.revealFiles(ids) }
                .disabled(!inspector.canReveal(ids))
        } primaryAction: { ids in
            inspector.openFiles(ids)
        }
        .onKeyPress(.space) {
            guard editable, inspector.renamedFile == nil, !inspector.fileSelection.isEmpty else { return .ignored }
            inspector.toggleWanted(inspector.fileSelection)
            return .handled
        }
        .accessibilityLabel("Files")
    }

    private func priorityChoices(_ ids: Set<String>, current: Int?) -> some View {
        ForEach([1, 0, -1], id: \.self) { value in
            Toggle(Format.priority(value), isOn: Binding(get: { current == value },
                                                         set: { _ in inspector.setPriority(value, ids) }))
        }
    }

    static func spoken(_ mark: TorrentFiles.Mark) -> String {
        switch mark {
        case .all: String(localized: "Selected")
        case .some: String(localized: "Partly selected")
        case .none: String(localized: "Not selected")
        }
    }
}

struct FileProgressCell: View {
    let node: FileNode

    var body: some View {
        if let progress = node.progress {
            let fraction = Double(progress) / 1_000
            HStack(spacing: 6) {
                ProgressView(value: fraction)
                    .accessibilityHidden(true)
                Text(Format.percent(fraction)).monospacedDigit()
            }
            .accessibilityElement(children: .ignore)
            .accessibilityLabel("Progress")
            .accessibilityValue(Format.percent(fraction))
        } else {
            Text(Format.none).accessibilityLabel("Progress unknown")
        }
    }
}
