import MacDMModels
import SwiftUI

/// The files of a torrent as an outline with check marks and priorities.
struct TorrentFileList: View {
    let files: TorrentFiles
    /// Received bytes, in the order of `files.files`. Empty: not shown.
    var progress: [TorrentProgress.FileProgress] = []
    var isEditable = true
    /// Called after each change by the owner.
    var changed: () -> Void = {}

    var body: some View {
        List(files.tree, children: \.children) { row($0) }
            .listStyle(.bordered)
            .environment(\.defaultMinListRowHeight, 22)
            .accessibilityLabel("Files")
            .accessibilityIdentifier("torrent.files")
    }

    private func row(_ node: TorrentNode) -> some View {
        let mark = files.mark(node)
        return HStack(spacing: 6) {
            if isEditable {
                FileCheckbox(name: node.name, mark: mark) { set(wanted: $0, node) }
                    .accessibilityLabel(mark == .some ? String(localized: "\(node.name), partly selected") : node.name)
            }
            FileSymbol(isFolder: node.children != nil)
            Text(node.name)
                .lineLimit(1)
                .truncationMode(.middle)
                .help(node.name)
                .foregroundStyle(mark == .none ? .secondary : .primary)
            Spacer(minLength: 8)
            if let fraction = fraction(node), mark != .none {
                Text(Format.percent(fraction)).foregroundStyle(.secondary)
            }
            Text(Format.bytes(node.length)).foregroundStyle(.secondary)
            if isEditable { priorityMenu(node, isWanted: mark != .none) }
        }
        .monospacedDigit()
        .font(.callout)
    }

    private func priorityMenu(_ node: TorrentNode, isWanted: Bool) -> some View {
        let current = files.priority(node)
        return Menu {
            ForEach([1, 0, -1], id: \.self) { value in
                Toggle(Format.priority(value), isOn: Binding(get: { current == value }, set: { _ in
                    files.setPriority(value, node)
                    changed()
                }))
            }
        } label: {
            Text(current.map(Format.priority) ?? String(localized: "Mixed"))
        }
        .menuStyle(.borderlessButton)
        .fixedSize()
        .frame(width: 72, alignment: .trailing)
        .disabled(!isWanted)
        .accessibilityLabel("Priority of \(node.name)")
    }

    private func set(wanted: Bool, _ node: TorrentNode) {
        files.setWanted(wanted, node)
        changed()
    }

    private func fraction(_ node: TorrentNode) -> Double? {
        guard progress.count == files.files.count, node.length > 0 else { return nil }
        let received = node.indices.reduce(0.0) { $0 + Double(progress[$1].received) }
        return min(1, max(0, received / Double(node.length)))
    }
}

/// A folder of which some files are chosen shows a dash; a click then chooses them all.
struct FileCheckbox: View {
    let name: String
    let mark: TorrentFiles.Mark
    let set: (Bool) -> Void

    var body: some View {
        // A checkbox is mixed when its sources differ. The second one only says that they do.
        let first = Binding(get: { mark != .none }, set: { set($0) })
        Toggle(sources: mark == .some ? [first, .constant(false)] : [first], isOn: \.self) { Text(name) }
            .toggleStyle(.checkbox)
            .labelsHidden()
    }
}

/// As wide for a file as for a folder, so that the names line up.
struct FileSymbol: View {
    let isFolder: Bool

    var body: some View {
        Image(systemName: isFolder ? "folder" : "doc")
            .foregroundStyle(.secondary)
            .frame(width: 18)
            .accessibilityHidden(true)
    }
}

/// "2 of 5 files, 1.2 GB" with Select All and Select None.
struct TorrentSelectionSummary: View {
    let files: TorrentFiles

    var body: some View {
        HStack {
            Text("\(files.selectedCount) of \(files.files.count) files, \(Format.bytes(files.selectedBytes))")
                .monospacedDigit()
                .foregroundStyle(.secondary)
                .accessibilityIdentifier("torrent.selection")
            Spacer()
            Button("Select All") { files.setAll(wanted: true) }
            Button("Select None") { files.setAll(wanted: false) }
        }
        .controlSize(.small)
    }
}

/// How long a torrent seeds.
struct SeedingPicker: View {
    let title: LocalizedStringKey
    /// Offers the default from the settings.
    var offersDefault = true
    @Binding var choice: SeedingChoice

    var body: some View {
        Picker(title, selection: $choice.kind) {
            if offersDefault { Text("Default").tag(SeedingChoice.Kind.standard) }
            Text("Stop when complete").tag(SeedingChoice.Kind.stop)
            Text("Until a ratio").tag(SeedingChoice.Kind.ratio)
            Text("For a time").tag(SeedingChoice.Kind.minutes)
            Text("Until I stop it").tag(SeedingChoice.Kind.forever)
        }
        switch choice.kind {
        case .ratio:
            TextField("Uploaded for each byte downloaded", value: $choice.ratio, format: .number.precision(.fractionLength(0...2)))
        case .minutes:
            TextField("Minutes", value: $choice.minutes, format: .number)
        case .standard, .stop, .forever: EmptyView()
        }
    }
}

/// "Choose Files…" on a torrent in the list.
struct TorrentFilesSheet: View {
    let model: AppModel
    let id: Job.ID
    @State private var files: TorrentFiles
    @Environment(\.dismiss) private var dismiss

    init(model: AppModel, id: Job.ID) {
        self.model = model
        self.id = id
        _files = State(initialValue: TorrentFiles(model.boxes[id]?.row.job.torrent?.files ?? []))
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Choose Files").font(.headline)
            TorrentFileList(files: files).frame(height: 280)
            TorrentSelectionSummary(files: files)
            HStack {
                Spacer()
                Button("Cancel", role: .cancel) { dismiss() }
                    .keyboardShortcut(.cancelAction)
                Button("OK") {
                    model.update(id, .torrentFiles(files.files))
                    dismiss()
                }
                .keyboardShortcut(.defaultAction)
                .disabled(files.selectedCount == 0)
            }
        }
        .padding(20)
        .frame(width: 520)
    }
}
