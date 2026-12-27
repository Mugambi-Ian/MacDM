import AppKit
import MacDMImport
import MacDMModels

/// The browser importer as the app sees it, so that its views can be tested with a fake.
protocol BrowserImporting: Sendable {
    /// Counts what the browsers' lists hold. Writes nothing.
    func scan(progress: @escaping @Sendable (BrowserImportProgress) -> Void) async throws -> BrowserScan
    func importDownloads(_ selection: BrowserImportSelection,
                         progress: @escaping @Sendable (BrowserImportProgress) -> Void) async throws -> BrowserImportSummary
}

struct LiveBrowserImporter: BrowserImporting {
    private let importer: BrowserImporter

    init(paths: AppPaths, supportDirectory: URL, queue: any QueueFacade, settings: any SettingsStoring, resume: any ResumeStoring,
         isRunning: @escaping @Sendable (ChromiumBrowser) async -> Bool) {
        let fallback = paths.defaultDownloadDirectory.path(percentEncoded: false)
        importer = BrowserImporter(environment: BrowserImportEnvironment(
            supportDirectory: supportDirectory, dataDirectory: paths.dataDirectory,
            existingJobs: { await queue.allJobs() }, inserter: FacadeInserter(queue: queue), resumeStore: resume,
            downloadDirectory: { (try? await settings.load())?.downloadDirectory ?? fallback }, isRunning: isRunning))
    }

    /// A query only: MacDM never signals or quits a browser.
    @MainActor
    static func isRunning(_ browser: ChromiumBrowser) -> Bool {
        !NSRunningApplication.runningApplications(withBundleIdentifier: browser.bundleIdentifier).isEmpty
    }

    func scan(progress: @escaping @Sendable (BrowserImportProgress) -> Void) async throws -> BrowserScan {
        try await importer.scan(progress: progress)
    }

    func importDownloads(_ selection: BrowserImportSelection,
                         progress: @escaping @Sendable (BrowserImportProgress) -> Void) async throws -> BrowserImportSummary {
        try await importer.importDownloads(selection, progress: progress)
    }
}

/// Which profiles there are, and whether MacDM's extension is in them.
protocol ExtensionFinding: Sendable {
    func profiles() async -> [BrowserProfile]
    func state(of profile: BrowserProfile) async -> ExtensionDetector.State
}

extension ExtensionDetector: ExtensionFinding {
    func profiles() async -> [BrowserProfile] { browsers().flatMap(\.profiles) }
}
