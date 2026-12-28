import Foundation
import MacDMImport
import MacDMModels

/// The importer of other download managers and torrent apps as the app sees it, so that its views can
/// be tested with a fake.
protocol OtherAppImporting: Sendable {
    /// Counts what the apps found on this Mac have. Writes nothing.
    func scan(progress: @escaping @Sendable (OtherAppProgress) -> Void) async throws -> OtherAppScan
    func importDownloads(from apps: Set<OtherApp>, progress: @escaping @Sendable (OtherAppProgress) -> Void) async throws -> OtherAppImportSummary
    /// At launch, when the list is loaded: takes back what an import had made when a crash ended it.
    func recover() async
}

extension OtherAppImporting {
    func recover() async {}
}

struct LiveOtherAppImporter: OtherAppImporting {
    private let importer: OtherAppImporter

    init(paths: AppPaths, homeDirectory: URL, queue: any QueueFacade, settings: any SettingsStoring) {
        let fallback = paths.defaultDownloadDirectory.path(percentEncoded: false)
        importer = OtherAppImporter(environment: OtherAppEnvironment(
            homeDirectory: homeDirectory, paths: paths, existingJobs: { await queue.allJobs() }, inserter: FacadeInserter(queue: queue),
            downloadDirectory: { (try? await settings.load())?.downloadDirectory ?? fallback },
            saveList: { (try? await queue.save()) != nil }))
    }

    func recover() async { await importer.recover() }

    func scan(progress: @escaping @Sendable (OtherAppProgress) -> Void) async throws -> OtherAppScan { try await importer.scan(progress: progress) }

    func importDownloads(from apps: Set<OtherApp>, progress: @escaping @Sendable (OtherAppProgress) -> Void) async throws -> OtherAppImportSummary {
        try await importer.importDownloads(from: apps, progress: progress)
    }
}
