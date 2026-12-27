import Foundation
import MacDMModels
import MacDMStore

/// What Settings and the import sheet need beyond the queue and the settings store. On the real queue
/// these are the instances that the engine and queue use.
struct SupportServices {
    var paths: AppPaths
    var secrets: any SecretStoring
    var hostProfiles: any HostProfileStoring
    var importer: any HyperDMImporting
    /// No `settings.json` yet when the app started (spec/03 section 3.1).
    var isFirstLaunch: Bool
    /// Off while hosting unit tests.
    var offersImportOnLaunch: Bool

    static func make(for services: AppServices,
                     environment: [String: String] = ProcessInfo.processInfo.environment) -> SupportServices {
        let isTestHost = environment["XCTestConfigurationFilePath"] != nil
        let paths = services.stack?.paths ?? paths(environment: environment)
        let isDevelopment = paths.dataDirectory != AppPaths.current(environment: [:]).dataDirectory
        let secrets = services.stack?.secrets ?? CoreStack.secrets(paths: paths)
        return SupportServices(
            paths: paths, secrets: secrets,
            hostProfiles: services.stack?.hostProfiles ?? FileHostProfileStore(paths: paths),
            importer: LiveHyperDMImporter(
                paths: paths, queue: services.queue, settings: services.settings, secrets: secrets,
                resume: services.stack?.resume ?? FileResumeStore(paths: paths),
                // Development and test runs look at nothing that belongs to the real HyperDM.
                hyperDMVersion: isDevelopment ? { nil } : LiveHyperDMImporter.installedVersion),
            isFirstLaunch: services.stack?.settings.isFirstLaunch
                ?? !FileManager.default.fileExists(atPath: paths.settingsFile.path(percentEncoded: false)),
            offersImportOnLaunch: !isTestHost)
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
