import Foundation
import MacDMImport
import MacDMModels
import Observation

/// One line of the import preview: what would happen to one of HyperDM's downloads.
struct ImportRow: Identifiable, Equatable {
    enum Result: Equatable {
        /// "Import and continue from X of Y".
        case resume(from: Int64, of: Int64?)
        /// "Import, start from the beginning".
        case fresh(reason: String)
        /// A finished or failed download, listed as it is.
        case asIs(JobStatus)
        case skip(reason: String)
    }

    var id: Job.ID
    var name: String
    var size: Int64?
    var result: Result
    /// Non-nil when continuing needs a full copy of this many bytes, which the owner must allow.
    var copySize: Int64?
    var warnings: [String]

    var title: String {
        switch result {
        case .resume(let from, let total):
            if let total {
                String(localized: "Import and continue from \(Format.bytes(from)) of \(Format.bytes(total))")
            } else {
                String(localized: "Import and continue from \(Format.bytes(from))")
            }
        case .fresh: String(localized: "Import, start from the beginning")
        case .asIs(.completed): String(localized: "Import as completed")
        case .asIs: String(localized: "Import as failed")
        case .skip: String(localized: "Skip")
        }
    }

    var reason: String? {
        switch result {
        case .fresh(let reason), .skip(let reason): reason
        case .resume, .asIs: nil
        }
    }

    var symbol: String {
        switch result {
        case .resume: "arrow.clockwise.circle"
        case .fresh: "arrow.down.circle"
        case .asIs(.completed): "checkmark.circle"
        case .asIs: "exclamationmark.circle"
        case .skip: "minus.circle"
        }
    }

    var isSkipped: Bool { if case .skip = result { true } else { false } }
}

/// The state of the import sheet (spec/05 section 9): plan, preview, commit, result.
@Observable @MainActor
final class ImportSession: Identifiable {
    enum Phase: Equatable {
        case loading
        case preview
        case committing
        case finished(ImportReport)
        case failed(String)
    }

    nonisolated let id = UUID()
    private(set) var phase = Phase.loading
    private(set) var plan: ImportPlan?
    private(set) var isRepeat = false
    private(set) var isChecking = false
    /// The download being adopted, and the fraction done when it is being copied.
    private(set) var current: (name: String, fraction: Double?)?

    var importSettings = true
    /// Only on a repeat import.
    var replaceSettings = false
    var continuePartials = true
    /// Downloads for which the owner agreed to a full copy.
    var copies: Set<Job.ID> = []

    @ObservationIgnored private let importer: any HyperDMImporting
    @ObservationIgnored private let didImport: @MainActor () async -> Void

    init(importer: any HyperDMImporting, didImport: @escaping @MainActor () async -> Void = {}) {
        self.importer = importer
        self.didImport = didImport
    }

    var isHyperDMRunning: Bool { plan?.hyperDMWasRunning == true }

    /// First load and "Check Again".
    func load() async {
        guard !isChecking, phase != .committing else { return }
        isChecking = true
        defer { isChecking = false }
        do {
            let plan = try await importer.makePlan()
            isRepeat = await importer.isRepeatImport()
            self.plan = plan
            phase = .preview
        } catch ImportError.notFound {
            phase = .failed(String(localized: "No data from Hyper Download Manager was found."))
        } catch {
            phase = .failed(String(localized: "The data from Hyper Download Manager could not be read. Try again."))
        }
    }

    var rows: [ImportRow] {
        (plan?.jobs ?? []).map { item in
            var copySize: Int64?
            let result: ImportRow.Result
            switch item.action {
            case .skip(let reason):
                result = .skip(reason: reason)
            case .importFresh(let reason):
                result = item.job.status == .completed || item.job.status == .failed
                    ? .asIs(item.job.status) : .fresh(reason: reason)
            case .adopt(let candidate):
                if !continuePartials {
                    result = .fresh(reason: String(localized: "Continuing partial downloads is turned off"))
                } else {
                    if candidate.needsFullCopy { copySize = item.job.totalBytes ?? candidate.recordedBytes }
                    if candidate.needsFullCopy && !copies.contains(item.id) {
                        result = .fresh(reason: String(localized: "This disk cannot clone files. Turn on Copy to continue."))
                    } else {
                        result = .resume(from: candidate.recordedBytes, of: item.job.totalBytes)
                    }
                }
            }
            return ImportRow(id: item.id, name: item.job.name, size: item.job.totalBytes, result: result,
                             copySize: copySize, warnings: item.warnings)
        }
    }

    var subtitle: String {
        guard let plan else { return "" }
        let count = plan.jobs.count
        if plan.settingsImported.isEmpty {
            return count == 1 ? String(localized: "1 download") : String(localized: "\(count) downloads")
        }
        return count == 1
            ? String(localized: "1 download and your settings")
            : String(localized: "\(count) downloads and your settings")
    }

    var options: ImportOptions {
        ImportOptions(importSettings: isRepeat ? replaceSettings : importSettings,
                      replaceExistingSettings: isRepeat && replaceSettings,
                      adoptPartialFiles: continuePartials && !isHyperDMRunning,
                      allowFullCopy: copies)
    }

    var canImport: Bool {
        guard phase == .preview, !isChecking, let plan else { return false }
        return rows.contains { !$0.isSkipped } || (options.importSettings && !plan.settingsImported.isEmpty)
    }

    func commit() async {
        guard canImport, let plan else { return }
        let options = options
        phase = .committing
        var names: [Job.ID: String] = [:]
        for item in plan.jobs { names[item.id] = item.job.name }
        for await event in await importer.commit(plan, options: options) {
            switch event {
            case .adopting(let id):
                current = (names[id] ?? "", nil)
            case .copying(let id, let fraction):
                current = (names[id] ?? "", min(max(fraction, 0), 1))
            case .finished(let report):
                await didImport()
                phase = .finished(report)
            case .failed(let error):
                phase = .failed(error.message)
            }
        }
        current = nil
        if phase == .committing {
            phase = .failed(String(localized: "The import did not finish. Try again."))
        }
    }
}
