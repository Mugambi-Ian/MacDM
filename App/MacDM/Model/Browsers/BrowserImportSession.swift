import Foundation
import MacDMImport
import MacDMModels
import Observation

/// One profile in the list of what can be imported.
struct BrowserImportRow: Identifiable, Equatable {
    var id: BrowserProfile.ID
    var title: String
    var detail: String
    /// Something the owner may want to do something about.
    var isProblem = false
    var canImport: Bool
}

/// The state behind importing from browsers: look, choose, import, result. Both the sheet and the
/// welcome window use it.
@Observable @MainActor
final class BrowserImportSession: Identifiable {
    enum Phase: Equatable {
        case idle
        case scanning
        case ready
        case importing
        case finished(BrowserImportSummary)
        case failed(String)
    }

    nonisolated let id = UUID()
    private(set) var phase = Phase.idle
    private(set) var scan: BrowserScan?
    private(set) var progressText = ""
    /// nil while there is nothing to measure.
    private(set) var progressFraction: Double?

    var selected: Set<BrowserProfile.ID> = []
    /// What the owner cancelled in the browser is off until they ask for it: they stopped it for a
    /// reason, and "Resume All" would start every one of them.
    var kinds: Set<BrowserDownloadKind> = [.finished, .unfinished]
    var continuesPartialFiles = true

    @ObservationIgnored private let importer: any BrowserImporting
    @ObservationIgnored private var work: Task<Void, Never>?
    /// What arrives from a run that was stopped is ignored.
    @ObservationIgnored private var run = 0

    init(importer: any BrowserImporting) { self.importer = importer }

    var isBusy: Bool { phase == .scanning || phase == .importing }

    // MARK: Looking

    /// First load and "Check Again".
    func load() async {
        guard !isBusy else { return }
        let isFirst = scan == nil
        await perform(.scanning) { [importer] progress in
            let scan = try await importer.scan(progress: progress)
            return { session in
                session.scan = scan
                if isFirst { session.selected = Set(scan.profiles.filter { !$0.counts.isEmpty }.map(\.id)) }
                session.phase = .ready
            }
        }
    }

    // MARK: Importing

    var selection: BrowserImportSelection {
        let present = Set((scan?.profiles ?? []).map(\.id))
        return BrowserImportSelection(profiles: selected.intersection(present), kinds: kinds, continuesPartialFiles: continuesPartialFiles)
    }

    /// Of the chosen profiles.
    func count(_ kind: BrowserDownloadKind) -> Int { chosen.reduce(0) { $0 + ($1.counts[kind] ?? 0) } }
    var continuable: Int { kinds.contains(.unfinished) ? chosen.reduce(0) { $0 + $1.continuable } : 0 }
    private var chosen: [BrowserScan.Profile] { (scan?.profiles ?? []).filter { selected.contains($0.id) } }

    var canImport: Bool { phase == .ready && chosen.contains { $0.count(kinds) > 0 } }

    func startImport() async {
        guard canImport else { return }
        let selection = selection
        await perform(.importing) { [importer] progress in
            let summary = try await importer.importDownloads(selection, progress: progress)
            return { $0.phase = .finished(summary) }
        }
    }

    /// Stops what is going on. Nothing has been added by an import that did not finish.
    func cancel() {
        guard isBusy else { return }
        run += 1
        work?.cancel()
        phase = scan == nil ? .idle : .ready
    }

    /// When quitting: also waits until the copies that were made are gone.
    func stop() async {
        cancel()
        await work?.value
    }

    private func perform(_ busy: Phase, _ body: @escaping @Sendable (@escaping @Sendable (BrowserImportProgress) -> Void) async throws
        -> @MainActor @Sendable (BrowserImportSession) -> Void) async {
        run += 1
        let current = run
        let before = work
        phase = busy
        progressText = busy == .scanning ? String(localized: "Looking for browsers…") : String(localized: "Importing…")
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
                if run == current { phase = .failed(String(localized: "The browsers’ downloads could not be read. Try again.")) }
            }
        }
        work = task
        await task.value
    }

    private func show(_ progress: BrowserImportProgress) {
        switch progress {
        case .reading(let profile, let number, let count):
            progressText = String(localized: "Reading \(BrowserImportWording.title(profile))…")
            progressFraction = count > 1 ? Double(number - 1) / Double(count) : nil
        case .continuing(let name, let fraction):
            progressText = String(localized: "Copying the partial file of “\(name)”…")
            progressFraction = min(max(fraction, 0), 1)
        }
    }

    // MARK: Rows

    var rows: [BrowserImportRow] {
        (scan?.profiles ?? []).map { found in
            let title = BrowserImportWording.title(found.profile)
            if let problem = found.problem {
                return BrowserImportRow(id: found.id, title: title, detail: problem.message, isProblem: problem != .missing, canImport: false)
            }
            return BrowserImportRow(id: found.id, title: title, detail: BrowserImportWording.counts(found), canImport: !found.counts.isEmpty)
        } + (scan?.withoutProfiles ?? []).map {
            BrowserImportRow(id: $0.id, title: $0.name, detail: String(localized: "No profile was found."), canImport: false)
        }
    }

    /// Left out whatever is chosen, over the chosen profiles.
    var leftOut: [BrowserLeftOutReason: Int] {
        chosen.reduce(into: [:]) { $0.merge($1.leftOut, uniquingKeysWith: +) }
    }
}

enum BrowserImportWording {
    static func title(_ profile: BrowserProfile) -> String { "\(profile.browser.name) – \(profile.name)" }

    static func title(_ kind: BrowserDownloadKind) -> String {
        switch kind {
        case .finished: String(localized: "Finished downloads")
        case .unfinished: String(localized: "Unfinished downloads")
        case .cancelled: String(localized: "Canceled downloads")
        case .missingFile: String(localized: "Finished downloads whose file is gone")
        }
    }

    static func detail(_ kind: BrowserDownloadKind) -> String {
        switch kind {
        case .finished: String(localized: "The files stay where they are.")
        case .unfinished, .cancelled: String(localized: "They arrive paused.")
        case .missingFile: String(localized: "Listed as history only.")
        }
    }

    static func counts(_ found: BrowserScan.Profile) -> String {
        let parts = BrowserDownloadKind.allCases.compactMap { kind -> String? in
            guard let count = found.counts[kind], count > 0 else { return nil }
            return switch kind {
            case .finished: String(localized: "Finished: \(count.formatted())")
            case .unfinished: String(localized: "Unfinished: \(count.formatted())")
            case .cancelled: String(localized: "Canceled: \(count.formatted())")
            case .missingFile: String(localized: "File gone: \(count.formatted())")
            }
        }
        if !parts.isEmpty { return parts.formatted(.list(type: .and, width: .narrow)) }
        return found.leftOut.isEmpty ? String(localized: "No downloads") : String(localized: "Nothing new to import")
    }

    static func reason(_ reason: BrowserLeftOutReason) -> String {
        switch reason {
        case .dangerous: String(localized: "The browser warned about the file and it was not kept")
        case .unsupportedLink: String(localized: "Made by a page or an extension, without a web link")
        case .fromForm: String(localized: "Sent for with a form, so the link alone does not bring it")
        case .alreadyInMacDM: String(localized: "Already in MacDM")
        case .repeated: String(localized: "Listed more than once")
        case .stillDownloading: String(localized: "Still downloading in the browser")
        case .unusable: String(localized: "The entry is incomplete")
        case .tooMany: String(localized: "Too many for one import. Import again for the rest")
        }
    }

    static func total(_ summary: BrowserImportSummary) -> String {
        switch summary.total {
        case 0: String(localized: "Nothing new was imported")
        case 1: String(localized: "1 download was imported")
        default: String(localized: "\(summary.total.formatted()) downloads were imported")
        }
    }

    static func continued(_ summary: BrowserImportSummary) -> String {
        String(localized: "Continued where the browser stopped (\(Format.bytes(summary.continuedBytes)) kept)")
    }
}
