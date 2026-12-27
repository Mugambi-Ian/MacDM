import Foundation
import MacDMImport
import MacDMModels
import MacDMStore

/// What Settings and the import sheet need beyond the queue and the settings store. On the real queue
/// these are the instances that the engine and queue use.
struct SupportServices {
    var paths: AppPaths
    var secrets: any SecretStoring
    var hostProfiles: any HostProfileStoring
    var importer: any HyperDMImporting
    var browserImporter: any BrowserImporting
    /// Every download manager and torrent app but HyperDM.
    var otherApps: any OtherAppImporting
    /// Looks for MacDM's extension in the browsers' profiles.
    var extensions: any ExtensionFinding
    /// Which browsers are installed; asks Launch Services only.
    var installedBrowsers: @MainActor () -> [ChromiumBrowser] = { ChromiumBrowser.installed() }
    /// Copies the extension to where the browsers load it from. nil: this app has none.
    var prepareExtension: @MainActor () throws -> URL
    /// No `settings.json` yet when the app started (spec/03 section 3.1).
    var isFirstLaunch: Bool
    /// Off while hosting unit tests, and with sample data.
    var offersWelcome: Bool

    static func make(for services: AppServices,
                     environment: [String: String] = ProcessInfo.processInfo.environment) -> SupportServices {
        let isTestHost = environment["XCTestConfigurationFilePath"] != nil
        let paths = services.stack?.paths ?? paths(environment: environment)
        let isDevelopment = paths.dataDirectory != AppPaths.current(environment: [:]).dataDirectory
        let secrets = services.stack?.secrets ?? CoreStack.secrets(paths: paths)
        let resume = services.stack?.resume ?? FileResumeStore(paths: paths)
        let browserFolder = browserDirectory(paths: paths, isDevelopment: isDevelopment, environment: environment)
        return SupportServices(
            paths: paths, secrets: secrets,
            hostProfiles: services.stack?.hostProfiles ?? FileHostProfileStore(paths: paths),
            importer: LiveHyperDMImporter(
                paths: paths, queue: services.queue, settings: services.settings, secrets: secrets,
                resume: resume,
                // Development and test runs look at nothing that belongs to the real HyperDM.
                hyperDMVersion: isDevelopment ? { nil } : LiveHyperDMImporter.installedVersion),
            browserImporter: LiveBrowserImporter(
                paths: paths, supportDirectory: browserFolder, queue: services.queue, settings: services.settings, resume: resume,
                // A made-up browser folder does not belong to the browser that is running.
                isRunning: isDevelopment ? { _ in false } : LiveBrowserImporter.isRunning),
            otherApps: LiveOtherAppImporter(
                paths: paths, homeDirectory: importHome(paths: paths, isDevelopment: isDevelopment, environment: environment),
                queue: services.queue, settings: services.settings),
            extensions: ExtensionDetector(supportDirectory: browserFolder, extensionFolder: paths.webExtensionDirectory),
            prepareExtension: {
                guard let installer = ExtensionInstaller.bundled(into: paths) else { throw ExtensionInstaller.Failure.noBundledExtension }
                try installer.installIfNewer()
                return installer.destination
            },
            isFirstLaunch: services.stack?.settings.isFirstLaunch
                ?? !FileManager.default.fileExists(atPath: paths.settingsFile.path(percentEncoded: false)),
            offersWelcome: !isTestHost && services.sample == nil)
    }

    /// Where the browsers keep their data. As with HyperDM's folder, a development or test run never
    /// falls back to the owner's own.
    static func browserDirectory(paths: AppPaths, isDevelopment: Bool, environment: [String: String]) -> URL {
        if let folder = environment[AppPaths.browserDirectoryVariable], !folder.isEmpty {
            return URL(filePath: folder, directoryHint: .isDirectory)
        }
        return isDevelopment ? paths.dataDirectory.appending(path: "browsers", directoryHint: .isDirectory) : .applicationSupportDirectory
    }

    /// The home folder under which other apps keep their lists. Again never the owner's own in a
    /// development or test run.
    static func importHome(paths: AppPaths, isDevelopment: Bool, environment: [String: String]) -> URL {
        if let folder = environment[AppPaths.importHomeVariable], !folder.isEmpty {
            return URL(filePath: folder, directoryHint: .isDirectory)
        }
        return isDevelopment ? paths.dataDirectory.appending(path: "import-home", directoryHint: .isDirectory) : .homeDirectory
    }

    /// `AppPaths.current`, except that a development or test run never falls back to the owner's
    /// HyperDM folder: without `MACDM_HYPERDM_DIR` it looks inside its own data directory.
    static func paths(environment: [String: String]) -> AppPaths {
        var environment = environment
        if environment["XCTestConfigurationFilePath"] != nil, environment[AppPaths.dataDirectoryVariable] == nil {
            environment[AppPaths.dataDirectoryVariable] = URL.temporaryDirectory.appending(path: "macdm-tests").path
        }
        var paths = AppPaths.current(environment: environment)
        if environment[AppPaths.hyperDMDirectoryVariable]?.isEmpty != false,
           paths.dataDirectory != AppPaths.current(environment: [:]).dataDirectory {
            paths.hyperDMDirectory = paths.dataDirectory.appending(path: "hyperdm", directoryHint: .isDirectory)
        }
        return paths
    }
}
