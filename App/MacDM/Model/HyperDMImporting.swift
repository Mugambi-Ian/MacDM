import AppKit
import MacDMImport
import MacDMModels
import MacDMStore

/// The importer as the app sees it, so the sheet can be tested with a fake.
protocol HyperDMImporting: Sendable {
    /// Whether there is a `state.json` to import.
    func isAvailable() async -> Bool
    /// Reads and maps everything. Writes nothing.
    func makePlan() async throws -> ImportPlan
    func commit(_ plan: ImportPlan, options: ImportOptions) async -> AsyncStream<ImportEvent>
    func lastReport() async -> ImportReport?
    /// A repeat import keeps MacDM's settings unless the owner says otherwise (spec/03 section 3.1).
    func isRepeatImport() async -> Bool
}

/// `HyperDMImporter` behind the protocol, fed from whichever queue is behind the facade.
struct LiveHyperDMImporter: HyperDMImporting {
    static let bundleIdentifier = "com.hyperdm.hdm"

    private let importer: HyperDMImporter
    private let queue: any QueueFacade

    init(paths: AppPaths, queue: any QueueFacade, settings: any SettingsStoring, secrets: any SecretStoring,
         isHyperDMRunning: @escaping @Sendable () async -> Bool = LiveHyperDMImporter.isHyperDMRunning) {
        self.queue = queue
        importer = HyperDMImporter(environment: ImportEnvironment(
            paths: paths, existingJobs: { await queue.allJobs() }, inserter: FacadeInserter(queue: queue),
            resumeStore: FileResumeStore(paths: paths), secrets: secrets, settings: settings,
            isHyperDMRunning: isHyperDMRunning))
    }

    /// A query only: MacDM never signals or quits HyperDM.
    @MainActor
    static func isHyperDMRunning() -> Bool {
        !NSRunningApplication.runningApplications(withBundleIdentifier: bundleIdentifier).isEmpty
    }

    func isAvailable() async -> Bool { importer.isAvailable }
    func makePlan() async throws -> ImportPlan { try await importer.makePlan() }
    func commit(_ plan: ImportPlan, options: ImportOptions) async -> AsyncStream<ImportEvent> {
        await importer.commit(plan, options: options)
    }
    func lastReport() async -> ImportReport? { await importer.lastReport() }

    func isRepeatImport() async -> Bool {
        if await importer.lastReport() != nil { return true }
        return await queue.allJobs().contains { if case .hyperDM = $0.origin { true } else { false } }
    }
}

private struct FacadeInserter: JobInserting {
    let queue: any QueueFacade
    func insert(_ jobs: [Job]) async { await queue.insert(jobs) }
}
