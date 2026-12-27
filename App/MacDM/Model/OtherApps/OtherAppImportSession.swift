import Foundation
import MacDMImport
import Observation

/// One app in the list of what can be imported.
struct OtherAppRow: Identifiable, Equatable {
    var id: OtherApp
    var title: String
    var detail: String
    /// Something the owner may want to do something about.
    var isProblem = false
    var canImport: Bool
}

/// The state behind importing from other download managers and torrent apps: look, choose, import,
/// result. HyperDM, which has settings too, has an `ImportSession` of its own.
@Observable @MainActor
final class OtherAppImportSession {
    enum Phase: Equatable {
        case idle
        case scanning
        case ready
        case importing
        case finished(OtherAppImportSummary)
        case failed(String)
    }

    private(set) var phase = Phase.idle
    private(set) var scan: OtherAppScan?
    private(set) var progressText = ""
    /// nil while there is nothing to measure.
    private(set) var progressFraction: Double?
    var selected: Set<OtherApp> = []

    @ObservationIgnored private let importer: any OtherAppImporting
    @ObservationIgnored private var work: Task<Void, Never>?
    /// What arrives from a run that was stopped is ignored.
    @ObservationIgnored private var run = 0

    init(importer: any OtherAppImporting) { self.importer = importer }

    var isBusy: Bool { phase == .scanning || phase == .importing }

    /// First load and "Check Again".
    func load() async {
        guard !isBusy else { return }
        let isFirst = scan == nil
        await perform(.scanning) { [importer] progress in
            let scan = try await importer.scan(progress: progress)
            return { session in
                session.scan = scan
                if isFirst { session.selected = Set(scan.apps.filter { !$0.counts.isEmpty }.map(\.app)) }
                session.phase = .ready
            }
        }
    }

    private var chosen: [OtherAppScan.Found] { (scan?.apps ?? []).filter { selected.contains($0.app) } }
    var canImport: Bool { phase == .ready && chosen.contains { !$0.counts.isEmpty } }
    func count(_ kind: OtherAppDownloadKind) -> Int { chosen.reduce(0) { $0 + ($1.counts[kind] ?? 0) } }

    /// False when it was stopped, also when that came too late to undo it.
    @discardableResult
    func startImport() async -> Bool {
        guard canImport else { return true }
        let current = run + 1
        let apps = Set(chosen.map(\.app))
        await perform(.importing) { [importer] progress in
            let summary = try await importer.importDownloads(from: apps, progress: progress)
            return { $0.phase = .finished(summary) }
        }
        return run == current
    }

    /// Stops what is going on. Nothing has been added by an import that did not finish.
    func cancel() {
        guard isBusy else { return }
        run += 1
        work?.cancel()
        phase = scan == nil ? .idle : .ready
    }

    /// When quitting: also waits until what was made for the import is gone.
    func stop() async {
        cancel()
        await work?.value
    }

    private func perform(_ busy: Phase, _ body: @escaping @Sendable (@escaping @Sendable (OtherAppProgress) -> Void) async throws
        -> @MainActor @Sendable (OtherAppImportSession) -> Void) async {
        run += 1
        let current = run
        let before = work
        phase = busy
        progressText = busy == .scanning ? String(localized: "Looking for other apps…") : String(localized: "Importing…")
        progressFraction = nil
        let task = Task {
            // An import that was stopped may still be tidying up.
            await before?.value
            do {
                let finish = try await body { progress in
                    Task { @MainActor [weak self] in
                        guard let self, self.run == current, self.isBusy else { return }
                        self.show(progress)
                    }
                }
                // One that was stopped too late has imported all the same.
                if run == current || (busy == .importing && !isBusy) { finish(self) }
            } catch is CancellationError {
                if run == current { phase = scan == nil ? .idle : .ready }
            } catch {
                guard run == current else { return }
                phase = .failed(busy == .importing
                    ? String(localized: "The import did not finish, and nothing was added. Try again.")
                    : String(localized: "The other apps’ lists could not be read. Try again."))
            }
        }
        work = task
        await task.value
    }

    private func show(_ progress: OtherAppProgress) {
        switch progress {
        case .reading(let app): progressText = String(localized: "Reading the list of \(app.name)…")
        case .adding(let name, let fraction):
            progressText = String(localized: "Adding “\(name)”…")
            progressFraction = min(max(fraction, 0), 1)
        }
    }

    // MARK: Rows

    var rows: [OtherAppRow] {
        (scan?.apps ?? []).map { found in
            if let problem = found.problem {
                return OtherAppRow(id: found.app, title: found.app.name, detail: problem.message, isProblem: true, canImport: false)
            }
            return OtherAppRow(id: found.app, title: found.app.name, detail: OtherAppWording.counts(found), canImport: !found.counts.isEmpty)
        }
    }

    /// Left out whatever is chosen, over the chosen apps.
    var leftOut: [OtherAppLeftOutReason: Int] {
        chosen.reduce(into: [:]) { $0.merge($1.leftOut, uniquingKeysWith: +) }
    }
}

enum OtherAppWording {
    static func title(_ kind: OtherAppDownloadKind) -> String {
        switch kind {
        case .finished: String(localized: "Finished downloads")
        case .unfinished: String(localized: "Unfinished downloads")
        case .finishedTorrent: String(localized: "Complete torrents")
        case .unfinishedTorrent: String(localized: "Unfinished torrents")
        }
    }

    static func counts(_ found: OtherAppScan.Found) -> String {
        let parts = OtherAppDownloadKind.allCases.compactMap { kind -> String? in
            guard let count = found.counts[kind], count > 0 else { return nil }
            return switch kind {
            case .finished: String(localized: "Finished: \(count.formatted())")
            case .unfinished: String(localized: "Unfinished: \(count.formatted())")
            case .finishedTorrent: String(localized: "Complete torrents: \(count.formatted())")
            case .unfinishedTorrent: String(localized: "Unfinished torrents: \(count.formatted())")
            }
        }
        if !parts.isEmpty { return parts.formatted(.list(type: .and, width: .narrow)) }
        return found.leftOut.isEmpty ? String(localized: "No downloads") : String(localized: "Nothing new to import")
    }

    static func reason(_ reason: OtherAppLeftOutReason) -> String {
        switch reason {
        case .alreadyInMacDM: String(localized: "Already in MacDM")
        case .repeated: String(localized: "Listed more than once")
        case .unsupportedLink: String(localized: "Not a web or magnet link")
        case .noTorrent: String(localized: "The torrent file is missing or damaged")
        case .unusable: String(localized: "The entry is incomplete")
        case .tooMany: String(localized: "Too many for one import. Import again for the rest")
        }
    }

    static func total(_ summary: OtherAppImportSummary) -> String {
        switch summary.total {
        case 0: String(localized: "Nothing new was imported")
        case 1: String(localized: "1 download was imported")
        default: String(localized: "\(summary.total.formatted()) downloads were imported")
        }
    }

    /// The names of every app that is looked for.
    static var known: String { (["HyperDM"] + OtherApp.allCases.map(\.name)).formatted(.list(type: .and)) }
}
