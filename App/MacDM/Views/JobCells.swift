import MacDMModels
import SwiftUI
import UniformTypeIdentifiers

struct NameCell: View {
    let box: RowBox
    let model: AppModel

    var body: some View {
        let row = box.row
        let compact = model.settings.compactRows
        let note = row.statusNote(resumesAt: row.job.status == .waiting ? model.downloadsResumeAt : nil)
        HStack(spacing: 6) {
            Image(nsImage: FileIcon.icon(for: row.job))
                .resizable()
                .frame(width: 16, height: 16)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 1) {
                Text(row.job.name)
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .help(row.job.name)
                // Why a download waits is shown in compact rows too: it looks stuck otherwise.
                if let note, !compact || row.isError || row.hasExtractionProblem || row.isExtracting || row.job.torrentFilesProblem != nil || row.isWorkingOnFiles || row.job.status == .waiting {
                    HStack(spacing: 6) {
                        if row.hasExtractionProblem || row.job.status == .completed && row.job.torrentFilesProblem != nil {
                            Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange).accessibilityHidden(true).help(note)
                        }
                        Text(note)
                            .foregroundStyle(row.isError ? AnyShapeStyle(.red) : AnyShapeStyle(.secondary))
                            .lineLimit(1)
                            .help(note)
                        if row.canStartAnyway {
                            Button("Start Anyway") { model.perform(.startNow, on: [box.id]) }
                                .buttonStyle(.link)
                                .fixedSize()
                                .accessibilityIdentifier("row.startAnyway")
                        }
                        if row.isExtracting {
                            Button("Stop") { model.stopExtracting(box.id) }
                                .buttonStyle(.link)
                                .fixedSize()
                                .accessibilityIdentifier("row.stopExtracting")
                        } else if row.isWorkingOnFiles {
                            link("Stop", "row.stopFileWork", .stopFileWork)
                        } else if row.job.torrentFilesProblem != nil {
                            link("Locate…", "row.locate", .locate)
                            link("Download Again", "row.downloadAgain", .downloadAgain)
                        }
                        if row.wasNotExtracted, JobAction.extract.isEnabled(for: [ActionItem(row.job)]) {
                            Button("Extract Again") { model.perform(.extract, on: [box.id]) }
                                .buttonStyle(.link)
                                .fixedSize()
                                .accessibilityIdentifier("row.extractAgain")
                        }
                    }
                    .font(.caption)
                }
            }
        }
        // Rows with and without a second line are equally high.
        .frame(minHeight: compact ? nil : 30)
        .controlSize(compact ? .small : .regular)
        .accessibilityElement(children: .combine)
        .accessibilityLabel(note.map { "\(row.job.name), \($0)" } ?? row.job.name)
        .accessibilityIdentifier("row.name")
        .onAppear { model.visibleRowIDs.insert(box.id) }
        .onDisappear { model.visibleRowIDs.remove(box.id) }
        .popover(isPresented: Binding(
            get: { model.detailsID == box.id && model.detailsAnchoredToRow },
            set: { if !$0 && model.detailsID == box.id { model.detailsID = nil } }
        ), arrowEdge: .bottom) {
            DetailsView(model: model, box: box)
        }
    }

    private func link(_ title: LocalizedStringKey, _ identifier: String, _ action: JobAction) -> some View {
        Button(title) { model.perform(action, on: [box.id]) }
            .buttonStyle(.link)
            .fixedSize()
            .accessibilityIdentifier(identifier)
    }
}

/// System icons by extension, looked up once each.
@MainActor
enum FileIcon {
    private static var cache: [String: NSImage] = [:]

    /// A torrent of several files is a folder.
    static func icon(for job: Job) -> NSImage {
        job.torrent.map { $0.files.count > 1 } == true ? NSWorkspace.shared.icon(for: .folder) : icon(forName: job.name)
    }

    static func icon(forName name: String) -> NSImage {
        let pathExtension = (name as NSString).pathExtension.lowercased()
        if let icon = cache[pathExtension] { return icon }
        let icon = NSWorkspace.shared.icon(for: type(of: name, pathExtension))
        if cache.count < 500 { cache[pathExtension] = icon }
        return icon
    }

    /// Without an app for it, an archive would have the icon of a blank page.
    private static func type(of name: String, _ pathExtension: String) -> UTType {
        let type = UTType(filenameExtension: pathExtension) ?? .data
        return type.isDynamic && Category.classify(fileName: name) == .archives ? .zip : type
    }
}

struct TextCell: View {
    let box: RowBox
    let text: (JobRow) -> String

    var body: some View {
        let value = text(box.row)
        Text(value)
            .monospacedDigit()
            .lineLimit(1)
            .accessibilityLabel(value == Format.none ? String(localized: "Not available") : value)
    }
}

/// Download speed; for a torrent that is seeding, its upload speed with an arrow.
struct SpeedCell: View {
    let box: RowBox

    var body: some View {
        if box.row.job.status == .completed, let torrent = box.row.torrent, torrent.phase == .seeding {
            HStack(spacing: 2) {
                Image(systemName: "arrow.up").imageScale(.small)
                Text(Format.speed(torrent.uploadBytesPerSecond)).monospacedDigit().lineLimit(1)
            }
                .foregroundStyle(.secondary)
                .accessibilityElement(children: .ignore)
                .accessibilityLabel("Upload speed \(Format.speed(torrent.uploadBytesPerSecond))")
        } else {
            TextCell(box: box) { Format.speed($0.shownSpeed) }
        }
    }
}

struct AddedCell: View {
    let box: RowBox

    var body: some View {
        let date = box.row.job.createdAt
        Text(Format.added(date, now: RelativeClock.shared.now))
            .lineLimit(1)
            .help(date.formatted(date: .long, time: .shortened))
    }
}

struct ProgressCell: View {
    let box: RowBox

    var body: some View {
        let row = box.row
        if let title = row.extractionStepTitle {
            if let fraction = row.unpacking?.fraction {
                bar(fraction, label: title, word: title)
            } else {
                // The tool has not said yet how far it is.
                working(title)
            }
        } else if let work = row.fileWorkText {
            status(work).monospacedDigit()
        } else {
            state(row)
        }
    }

    @ViewBuilder private func state(_ row: JobRow) -> some View {
        switch row.job.status {
        case .completed where row.isDeleted: status(String(localized: "Deleted"))
        case .completed where row.torrent.map { $0.phase == .seeding && !$0.isQueuedForSeeding } == true:
            Label("Seeding", systemImage: "arrow.up.circle").foregroundStyle(.secondary).lineLimit(1)
        case .completed where row.torrent?.isQueuedForSeeding == true: status(String(localized: "Queued for seeding"))
        case .completed: status(String(localized: "Completed"))
        case .failed: Text("Failed").foregroundStyle(.red).lineLimit(1)
        case .queued: status(String(localized: "Queued"))
        case .waiting where row.activity.waitReason == .retry: status(String(localized: "Retrying"))
        case .waiting: status(String(localized: "Waiting"))
        case .paused where row.received == 0: status(String(localized: "Paused"))
        case .paused: bar(row.fraction, label: String(localized: "Paused"), word: String(localized: "Paused")).tint(.secondary)
        case .running: bar(row, label: String(localized: "Progress"))
        case .processing:
            bar(row.activity.stageFraction, label: String(localized: "Processing"))
        }
    }

    private func status(_ text: String) -> some View {
        Text(text).foregroundStyle(.secondary).lineLimit(1)
    }

    /// A bar that only moves.
    private func working(_ word: String) -> some View {
        HStack(spacing: 6) {
            ProgressView(value: nil as Double?)
                .progressViewStyle(.linear)
            Text(word).foregroundStyle(.secondary).lineLimit(1).fixedSize()
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(word)
    }

    private func bar(_ row: JobRow, label: String) -> some View {
        bar(row.fraction, label: label)
    }

    private func bar(_ fraction: Double?, label: String, word: String? = nil) -> some View {
        HStack(spacing: 6) {
            ProgressView(value: fraction)
                .progressViewStyle(.linear)
            if let word { Text(word).foregroundStyle(.secondary).lineLimit(1).fixedSize() }
            Text(fraction.map(Format.percent) ?? Format.none)
                .monospacedDigit()
                .frame(width: 38, alignment: .trailing)
        }
        // VoiceOver reads it as a progress indicator with a percentage.
        .accessibilityRepresentation {
            ProgressView(value: fraction ?? 0)
                .accessibilityLabel(label)
                .accessibilityValue(fraction.map(Format.percent) ?? String(localized: "Unknown"))
        }
    }
}

/// A download's cell. A folder's row is empty in most columns.
struct EntryCell<Content: View, Folder: View>: View {
    let entry: ListEntry
    @ViewBuilder let job: (RowBox) -> Content
    @ViewBuilder let folder: (FolderBox) -> Folder

    init(_ entry: ListEntry, @ViewBuilder job: @escaping (RowBox) -> Content, @ViewBuilder folder: @escaping (FolderBox) -> Folder) {
        (self.entry, self.job, self.folder) = (entry, job, folder)
    }

    var body: some View {
        switch entry {
        case .job(let box): job(box)
        case .folder(let box): folder(box)
        }
    }
}

extension EntryCell where Folder == EmptyView {
    init(_ entry: ListEntry, @ViewBuilder job: @escaping (RowBox) -> Content) {
        self.init(entry, job: job) { _ in EmptyView() }
    }
}

/// A folder of the tree: its name, and the whole path in the help tag and for VoiceOver.
struct FolderNameCell: View {
    let folder: FolderBox
    let compact: Bool

    var body: some View {
        HStack(spacing: 6) {
            Image(nsImage: Self.icon(folder.path))
                .resizable()
                .frame(width: 16, height: 16)
                .accessibilityHidden(true)
            Text(verbatim: folder.title)
                .fontWeight(.medium)
                .lineLimit(1)
                .truncationMode(.middle)
        }
        .frame(minHeight: compact ? nil : 30)
        .help(folder.path)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Folder \(folder.path), \(folder.countText)")
        .accessibilityIdentifier("row.folder")
    }

    private static func icon(_ path: String) -> NSImage {
        FileManager.default.fileExists(atPath: path)
            ? NSWorkspace.shared.icon(forFile: path) : NSWorkspace.shared.icon(for: .folder)
    }
}

/// A number about everything in a folder.
struct FolderTextCell: View {
    let folder: FolderBox
    let text: (FolderBox) -> String

    var body: some View {
        Text(text(folder))
            .monospacedDigit()
            .foregroundStyle(.secondary)
            .lineLimit(1)
    }
}
