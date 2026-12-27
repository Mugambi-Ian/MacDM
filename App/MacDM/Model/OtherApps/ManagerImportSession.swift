import Foundation
import MacDMImport
import Observation

/// Importing from download managers and torrent apps: HyperDM and all the others together. The sheet
/// and the welcome window both use it.
@Observable @MainActor
final class ManagerImportSession: Identifiable {
    nonisolated let id = UUID()
    /// nil when there is nothing of HyperDM's on this Mac.
    private(set) var hyperDM: ImportSession?
    var importsHyperDM = true
    let apps: OtherAppImportSession
    private(set) var isLooking = false

    @ObservationIgnored private let importer: any HyperDMImporting
    @ObservationIgnored private let didImport: @MainActor () async -> Void
    /// The window or sheet has gone: what has not begun does not begin any more.
    @ObservationIgnored private var isClosed = false

    init(support: SupportServices, didImport: @escaping @MainActor () async -> Void = {}) {
        importer = support.importer
        apps = OtherAppImportSession(importer: support.otherApps)
        self.didImport = didImport
    }

    /// Looks for what can be imported. What has been looked at already stays as it is.
    func load() async {
        isLooking = true
        defer { isLooking = false }
        if hyperDM == nil, await importer.isAvailable() { hyperDM = ImportSession(importer: importer, didImport: didImport) }
        async let own: Void? = hyperDM?.phase == .loading ? hyperDM?.load() : nil
        async let others: Void? = apps.phase == .idle ? apps.load() : nil
        _ = await (own, others)
    }

    /// Looked, and there is no app that MacDM knows.
    var isEmpty: Bool { !isLooking && hyperDM == nil && apps.phase == .ready && apps.rows.isEmpty }

    var isImporting: Bool { hyperDM?.phase == .committing || apps.phase == .importing }
    /// HyperDM's import, which also brings settings, cannot be stopped halfway.
    var canStop: Bool { apps.phase == .importing }
    private var wantsHyperDM: Bool { importsHyperDM && hyperDM?.canImport == true }
    var canImport: Bool { !isImporting && (wantsHyperDM || apps.canImport) }
    var isFinished: Bool {
        if case .finished = hyperDM?.phase { return true }
        if case .finished = apps.phase { return true }
        return false
    }

    /// HyperDM first: its list says more about a download that both have. False when it was stopped.
    @discardableResult
    func startImport() async -> Bool {
        guard canImport else { return true }
        if wantsHyperDM { await hyperDM?.commit() }
        guard !isClosed else { return false }
        guard apps.canImport else { return true }
        await apps.startImport()
        return apps.phase != .ready && !isClosed
    }

    func close() {
        isClosed = true
        apps.cancel()
    }

    /// When quitting: nothing begins any more, and what was made for an import is gone.
    func stop() async {
        isClosed = true
        await apps.stop()
    }

    func reopen() { isClosed = false }
}
