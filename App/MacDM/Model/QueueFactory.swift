import Foundation
import MacDMModels

/// The one place that decides which queue and settings store the app runs on. The integrator adds an
/// adapter for `QueueController` and returns it here.
struct AppServices {
    var queue: any QueueFacade
    var settings: any SettingsStoring
    /// Non-nil while the app runs on the in-memory queue; the Debug menu needs it.
    var sample: SampleQueue?
    /// Shown until the store has loaded.
    var initialSettings = Settings()
}

enum QueueFactory {
    static func make(environment: [String: String] = ProcessInfo.processInfo.environment) -> AppServices {
        var environment = environment
        // An app hosting unit tests must not look at the owner's folders.
        if environment["XCTestConfigurationFilePath"] != nil, environment[AppPaths.dataDirectoryVariable] == nil {
            environment[AppPaths.dataDirectoryVariable] = URL.temporaryDirectory.appending(path: "macdm-tests").path
        }
        let initial = Settings(paths: .current(environment: environment))
        let settings = SampleSettingsStore(initial)
        // Sample completed downloads get small real files, but only inside a development data directory.
        let overridden = environment[AppPaths.dataDirectoryVariable]?.isEmpty == false
        let sample = SampleQueue(settings: settings, writesPlaceholderFiles: overridden)
        return AppServices(queue: sample, settings: settings, sample: sample, initialSettings: initial)
    }
}
