import MacDMModels
import SwiftUI

/// The torrent's part of the details popover (spec/13 section 10.3).
struct TorrentDetails: View {
    let model: AppModel
    let job: Job
    let row: JobRow

    /// nil while the torrent is not active.
    @State private var live: TorrentProgress?
    @State private var files = TorrentFiles()
    @State private var showFiles = false

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            transfer
            seeding
            if let trackers = live?.trackers, !trackers.isEmpty {
                self.trackers(trackers)
            } else if let hosts = trackerHosts, !hosts.isEmpty {
                VStack(alignment: .leading, spacing: 4) {
                    Text("Trackers").font(.headline)
                    ForEach(hosts, id: \.self) { Text($0).lineLimit(1) }
                }
            }
            if !files.files.isEmpty { fileList }
        }
        .task(id: "\(job.id) \(job.status.rawValue)") {
            while !Task.isCancelled {
                live = await model.queue.torrentSnapshot(job.id)
                try? await Task.sleep(for: .seconds(1))
            }
        }
        .onAppear { files.show(job.torrent?.files ?? []) }
        .onChange(of: job.torrent?.files) { files.show(job.torrent?.files ?? []) }
        .accessibilityIdentifier("details.torrent")
    }

    private var transfer: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                Text("Torrent").font(.headline)
                if job.torrent?.isPrivate == true {
                    Label("Private torrent", systemImage: "lock").font(.caption).foregroundStyle(.secondary)
                }
            }
            Grid(alignment: .leading, horizontalSpacing: 12, verticalSpacing: 4) {
                value("Downloaded", Format.bytes(live?.downloadedBytes ?? job.torrent?.downloadedBytes ?? 0))
                value("Uploaded", Format.bytes(row.uploaded ?? 0))
                value("Ratio", Format.ratio(row.ratio))
                if let live {
                    value("Upload speed", Format.speed(live.uploadBytesPerSecond))
                    value("Peers", String(
                        localized: "\(live.peersConnected) connected, \(live.seedsConnected) of them complete, \(live.peersKnown) known"))
                    if job.status != .completed { value("Complete copies", Format.ratio(live.availability)) }
                    if live.peersFromDHT > 0 { value("Peers from DHT", live.peersFromDHT.formatted()) }
                    if live.peersFromExchange > 0 { value("Peers from other peers", live.peersFromExchange.formatted()) }
                }
            }
        }
        .monospacedDigit()
        .font(.callout)
    }

    private func value(_ title: LocalizedStringKey, _ text: String) -> some View {
        GridRow {
            Text(title).foregroundStyle(.secondary)
            Text(text)
        }
        .accessibilityElement(children: .combine)
    }

    private var seeding: some View {
        Form {
            SeedingPicker(title: "Seeding", choice: Binding(
                get: { SeedingChoice(job.torrent?.seedPolicy) },
                set: { model.update(job.id, .seedPolicy($0.policy)) }))
        }
    }

    /// For a torrent that is not active: never more than the host.
    private var trackerHosts: [String]? {
        job.torrent.map { torrent in
            var seen = Set<String>()
            return torrent.trackers.joined().compactMap { URL(string: $0)?.host() }.filter { seen.insert($0).inserted }
        }
    }

    private func trackers(_ rows: [TorrentProgress.TrackerRow]) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text("Trackers").font(.headline)
                Spacer()
                Button("Ask for More Peers") { model.perform(.reannounce, on: [job.id]) }.controlSize(.small)
            }
            ForEach(Array(rows.enumerated()), id: \.offset) { _, tracker in
                VStack(alignment: .leading, spacing: 1) {
                    HStack {
                        Image(systemName: Self.symbol(tracker.status))
                            .foregroundStyle(Self.tint(tracker.status))
                            .accessibilityHidden(true)
                        Text(tracker.host).lineLimit(1).truncationMode(.middle)
                        Spacer()
                        Text("\(tracker.peersReturned) peers").monospacedDigit().foregroundStyle(.secondary)
                    }
                    Text(Self.describe(tracker)).font(.caption).foregroundStyle(.secondary).lineLimit(2)
                }
            }
        }
        .font(.callout)
    }

    static func describe(_ tracker: TorrentProgress.TrackerRow) -> String {
        let status = switch tracker.status {
        case .notContacted: String(localized: "Not contacted yet")
        case .announcing: String(localized: "Asking…")
        case .working: String(localized: "Working")
        case .failed(TrackerValue.refusal): TrackerValue.refusal
        case .failed(let reason): String(localized: "Failed: \(reason)")
        }
        guard let next = tracker.nextAnnounce, next > .zero else { return status }
        return String(localized: "\(status), asked again in \(Format.timeLeft(next))")
    }

    private static func symbol(_ status: TorrentProgress.TrackerRow.Status) -> String {
        switch status {
        case .notContacted: "circle"
        case .announcing: "arrow.triangle.2.circlepath"
        case .working: "checkmark.circle.fill"
        case .failed(TrackerValue.refusal): "minus.circle"
        case .failed: "exclamationmark.circle.fill"
        }
    }

    private static func tint(_ status: TorrentProgress.TrackerRow.Status) -> Color {
        switch status {
        case .notContacted, .announcing: .secondary
        case .working: .green
        case .failed(TrackerValue.refusal): .secondary
        case .failed: .orange
        }
    }

    private var fileList: some View {
        DisclosureGroup("Files (\(files.files.count))", isExpanded: $showFiles) {
            TorrentFileList(files: files, progress: job.status == .completed ? [] : live?.files ?? [],
                            isEditable: JobAction.chooseFiles.isEnabled(for: [ActionItem(job)])) {
                // At least one file has to be left.
                if files.selectedCount > 0 {
                    model.update(job.id, .torrentFiles(files.files))
                } else {
                    files.show(job.torrent?.files ?? [])
                }
            }
            .frame(height: 180)
        }
    }
}
