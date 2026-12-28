import MacDMModels
import MacDMPost
import SwiftUI

/// The popover for one download (spec/05 section 8).
struct DetailsView: View {
    let model: AppModel
    let box: RowBox

    @State private var name = ""
    @State private var hash = ""
    @State private var limit = ""
    @State private var unit = SpeedUnit.kilobytes
    @State private var showAdvanced = false
    @State private var showValues = false
    @State private var contentHeight: CGFloat = 400

    private var row: JobRow { box.row }
    private var job: Job { box.row.job }
    private var isComplete: Bool { job.status == .completed }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                header
                progress
                if let progress = row.progress, !progress.segments.isEmpty, let total = row.total {
                    SegmentMap(segments: progress.segments, total: total, sources: progress.sources)
                }
                if row.isRunning, let samples = model.speedHistory[job.id], samples.count > 1 {
                    SpeedChart(samples: samples)
                }
                if row.isRunning, row.progress?.resumable == false, job.kind != .torrent {
                    Label("This server does not support resume. Pausing will restart the download.",
                          systemImage: "exclamationmark.triangle")
                        .font(.callout)
                }
                messages
                Divider()
                if job.kind == .torrent, job.torrent != nil {
                    TorrentDetails(model: model, job: job, row: row)
                } else {
                    sources
                }
                Divider()
                location
                Divider()
                options
                Divider()
                if job.kind == .http, showsIntegrity { integrity }
                advanced
            }
            .padding(12)
            .frame(width: 380, alignment: .leading)
            .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { contentHeight = $0 }
        }
        .frame(width: 380, height: min(contentHeight, 560))
        .onAppear(perform: load)
        .accessibilityIdentifier("details")
    }

    private var showsIntegrity: Bool {
        Checksum.isActive(model.settings) || job.expectedSHA256 != nil || job.verification != .none
    }

    private func load() {
        name = job.name
        hash = job.expectedSHA256 ?? ""
        if let current = job.speedLimit {
            unit = current >= SpeedUnit.megabytes.rawValue ? .megabytes : .kilobytes
            limit = (Double(current) / Double(unit.rawValue)).formatted(.number.grouping(.never))
        }
    }

    // MARK: Header and progress

    private var header: some View {
        HStack(spacing: 10) {
            Image(nsImage: FileIcon.icon(for: job))
                .resizable()
                .frame(width: 40, height: 40)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                if isComplete {
                    Text(job.name).font(.headline).textSelection(.enabled)
                } else {
                    TextField("Name", text: $name)
                        .font(.headline)
                        .textFieldStyle(.plain)
                        .accessibilityLabel("Name")
                        .onSubmit {
                            if !name.isEmpty, name != job.name { model.update(job.id, .name(name)) }
                        }
                }
                Text(statusLine).font(.callout).foregroundStyle(.secondary)
                if row.canStartAnyway {
                    Button("Start Anyway") { model.perform(.startNow, on: [job.id]) }
                        .controlSize(.small)
                        .accessibilityIdentifier("details.startAnyway")
                }
            }
        }
    }

    private var statusLine: String {
        if let note = row.statusNote(resumesAt: model.downloadsResumeAt), job.status != .failed { return note }
        return switch job.status {
        case .queued: String(localized: "Queued")
        case .running: String(localized: "Downloading")
        case .paused: String(localized: "Paused")
        case .waiting: String(localized: "Waiting")
        case .processing: String(localized: "Processing…")
        case .completed: row.isDeleted ? String(localized: "Deleted") : String(localized: "Completed")
        case .failed: String(localized: "Failed")
        }
    }

    @ViewBuilder private var progress: some View {
        VStack(alignment: .leading, spacing: 4) {
            if !isComplete {
                ProgressView(value: row.fraction)
                    .accessibilityLabel("Progress")
            }
            HStack {
                Text(sizeLine)
                Spacer()
                if row.isRunning || row.isExtracting && !row.isChecking {
                    Text(verbatim: "\(Format.speed(row.shownSpeed)) · \(Format.timeLeft(row.shownTimeLeft))")
                }
            }
            if let progress = row.progress, row.isRunning, job.kind != .torrent {
                if case .adaptive(let maximum) = job.connectionPolicy {
                    Text("\(progress.connectionsActive) connections (adaptive, up to \(maximum))")
                } else {
                    Text("\(progress.connectionsActive) connections")
                }
            }
        }
        .monospacedDigit()
        .font(.callout)
    }

    private var sizeLine: String {
        guard let total = row.total else { return Format.bytes(row.received) }
        if isComplete { return Format.bytes(total) }
        return String(localized: "\(Format.bytes(row.received)) of \(Format.bytes(total)) (\(Format.percent(row.fraction ?? 0)))")
    }

    // MARK: Sources and location

    private var sources: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("Sources").font(.headline)
            let total = max(1, row.progress?.sources.reduce(0) { $0 + $1.bytes } ?? 0)
            ForEach(Array(job.sources.enumerated()), id: \.offset) { index, source in
                let status = row.progress?.sources.first { $0.index == index }
                let state = status?.state ?? source.state
                HStack(spacing: 6) {
                    Image(systemName: Self.symbol(state))
                        .foregroundStyle(Self.tint(state))
                        .accessibilityLabel(Self.stateName(state))
                    Text(source.url.host() ?? source.url.redacted).lineLimit(1).truncationMode(.middle)
                    if source.role == .mirror { Text("Mirror").foregroundStyle(.secondary) }
                    Spacer()
                    if let status {
                        Text(Format.percent(Double(status.bytes) / Double(total))).monospacedDigit()
                    }
                }
                .help(source.url.redacted)
            }
            HStack {
                Button("Update Link…") { model.perform(.updateLink, on: [job.id]) }
                    .disabled(!JobAction.updateLink.isEnabled(for: [ActionItem(job)]))
                Button("Add Mirror…") { model.perform(.addMirror, on: [job.id]) }
                    .disabled(!JobAction.addMirror.isEnabled(for: [ActionItem(job)]))
            }
        }
    }

    private static func symbol(_ state: SourceState) -> String {
        switch state {
        case .unknown: "circle"
        case .ok: "checkmark.circle.fill"
        case .quarantined: "pause.circle.fill"
        case .dead: "xmark.circle.fill"
        }
    }

    private static func tint(_ state: SourceState) -> Color {
        switch state {
        case .unknown: .secondary
        case .ok: .green
        case .quarantined: .orange
        case .dead: .red
        }
    }

    private static func stateName(_ state: SourceState) -> String {
        switch state {
        case .unknown: String(localized: "Not checked")
        case .ok: String(localized: "Working")
        case .quarantined: String(localized: "Failing, will retry")
        case .dead: String(localized: "Not working")
        }
    }

    private var location: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("Location").font(.headline)
            FolderLabel(path: job.finalPath.map { URL(filePath: $0).deletingLastPathComponent().path(percentEncoded: false) }
                ?? job.destinationDirectory)
            Button("Show in Finder") { model.perform(.showInFinder, on: [job.id]) }
        }
    }

    // MARK: Options, integrity, messages

    private var options: some View {
        Form {
            if job.kind != .torrent {
                Picker("Connections", selection: Binding(
                    get: { ConnectionChoice(job.connectionPolicy) },
                    set: { model.update(job.id, .connectionPolicy($0.policy)) })) {
                    ForEach(ConnectionChoice.all, id: \.self) { Text($0.title).tag($0) }
                }
                .disabled(isComplete)
            }
            LabeledContent("Speed limit") {
                HStack {
                    TextField("Speed limit", text: $limit, prompt: Text("None"))
                        .labelsHidden()
                        .frame(width: 90)
                        .onSubmit(applyLimit)
                    Picker("Unit", selection: $unit) {
                        ForEach(SpeedUnit.allCases, id: \.self) { Text($0.title).tag($0) }
                    }
                    .labelsHidden()
                    .fixedSize()
                    .onChange(of: unit) { if !limit.isEmpty { applyLimit() } }
                }
            }
            .disabled(isComplete)
            Picker("Priority", selection: Binding(
                get: { job.priority.signum() }, set: { model.setPriority([job.id], $0) })) {
                ForEach([1, 0, -1], id: \.self) { Text(Format.priority($0)).tag($0) }
            }
            Picker("Category", selection: Binding(
                get: { job.autoCategory ? nil : Optional(job.category) }, set: { model.setCategory([job.id], $0) })) {
                Text("Automatic (\(job.category.title))").tag(Category?.none)
                ForEach(Category.allCases, id: \.self) { Text($0.title).tag(Category?.some($0)) }
            }
        }
    }

    private func applyLimit() {
        let value = unit.bytesPerSecond(limit)
        if value != nil || limit.isEmpty, value != job.speedLimit { model.update(job.id, .speedLimit(value)) }
    }

    private var integrity: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("Integrity").font(.headline)
            if isComplete {
                Text(job.expectedSHA256 ?? String(localized: "No SHA-256 provided"))
                    .textSelection(.enabled)
                    .font(job.expectedSHA256 == nil ? .callout : .callout.monospaced())
            } else {
                TextField("SHA-256", text: $hash, prompt: Text("SHA-256"))
                    .labelsHidden()
                    .accessibilityLabel("SHA-256")
                    .textFieldStyle(.roundedBorder)
                    .onSubmit {
                        let value = hash.trimmingCharacters(in: .whitespaces).lowercased()
                        if value.isEmpty {
                            model.update(job.id, .expectedSHA256(nil))
                        } else if value.count == 64 && value.allSatisfy(\.isHexDigit) {
                            model.update(job.id, .expectedSHA256(value))
                        } else {
                            hash = job.expectedSHA256 ?? ""
                        }
                    }
            }
            Text(verificationLine).font(.callout).foregroundStyle(.secondary)
        }
    }

    private var verificationLine: String {
        switch job.verification {
        case .passed: return String(localized: "Verified")
        case .failed: return String(localized: "Verification failed")
        case .pending: return String(localized: "Not verified yet")
        case .none:
            if isComplete, case .hyperDM(adopted: true) = job.origin {
                return String(localized: "Continued from Hyper Download Manager. Not independently verified.")
            }
            if isComplete, case .browserHistory(let name, adopted: true) = job.origin {
                return String(localized: "Continued from \(name). Not independently verified.")
            }
            return String(localized: "Not verified")
        }
    }

    @ViewBuilder private var messages: some View {
        if job.lastError != nil || !job.warnings.isEmpty || row.hasExtractionProblem {
            VStack(alignment: .leading, spacing: 4) {
                Text("Messages").font(.headline)
                if let error = job.lastError {
                    Text(error.message).foregroundStyle(.red)
                    if job.isChecksumMismatch {
                        Button("Keep Anyway") { model.perform(.keepAnyway, on: [job.id]) }
                            .accessibilityIdentifier("details.keepAnyway")
                    }
                    if let detail = error.detail {
                        Text(detail).font(.callout).foregroundStyle(.secondary)
                    }
                }
                ForEach(Array(job.warnings.enumerated()), id: \.offset) { Text($0.element) }
                if row.hasExtractionProblem {
                    // Usually it is among the warnings, and stays there.
                    if let problem = job.extraction?.problem, !job.warnings.contains(problem) { Text(problem) }
                    Button("Dismiss Warning in the List") { model.dismissExtractionProblem(job.id) }
                        .accessibilityIdentifier("details.dismissExtraction")
                }
            }
            .textSelection(.enabled)
        }
    }

    private var advanced: some View {
        DisclosureGroup("Advanced", isExpanded: $showAdvanced) {
            Form {
                LabeledContent("Referer", value: job.request.referer?.redacted ?? Format.none)
                LabeledContent("User-Agent", value: job.request.userAgent ?? String(localized: "Default"))
                if !job.request.headers.isEmpty {
                    LabeledContent("Headers") {
                        VStack(alignment: .trailing) {
                            ForEach(Array(job.request.headers.enumerated()), id: \.offset) { _, header in
                                Text(verbatim: showValues ? "\(header.name): \(header.value)" : header.name)
                            }
                            Button(showValues ? "Hide" : "Show") { showValues.toggle() }
                        }
                    }
                }
                LabeledContent("Cookie", value: job.request.hasCookie ? String(localized: "set") : String(localized: "not set"))
                LabeledContent("Created", value: date(job.createdAt))
                LabeledContent("Started", value: date(job.startedAt))
                LabeledContent("Completed", value: date(job.completedAt))
                LabeledContent("ID") { Text(job.id.uuidString).font(.caption.monospaced()) }
            }
            .textSelection(.enabled)
        }
    }

    private func date(_ date: Date?) -> String {
        date?.formatted(date: .abbreviated, time: .shortened) ?? Format.none
    }
}
