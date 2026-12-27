import Foundation
import MacDMModels
import MacDMQueue

/// The queue and settings store the app runs on.
struct AppServices {
    var queue: any QueueFacade
    var settings: any SettingsStoring
    /// Non-nil while the app runs on the in-memory queue; the Debug menu needs it.
    var sample: SampleQueue?
    /// Non-nil on the real queue: the stores that everything else must share.
    var stack: CoreStack?
    var prompts: OwnerPrompts?
    /// Shown until the store has loaded.
    var initialSettings = Settings()
}

enum QueueFactory {
    /// The launch argument `-MacDMSampleData`: `demo`, or a number of jobs (0 for an empty list).
    static let sampleArgument = "MacDMSampleData"

    static var sampleData: String? {
        #if DEBUG
        UserDefaults.standard.volatileDomain(forName: UserDefaults.argumentDomain)[sampleArgument] as? String
        #else
        nil
        #endif
    }

    static func make(environment: [String: String] = ProcessInfo.processInfo.environment,
                     sampleData: String? = QueueFactory.sampleData) -> AppServices {
        // An app hosting unit tests must not look at the owner's folders, nor start real downloads.
        if sampleData != nil || environment["XCTestConfigurationFilePath"] != nil { return sample(environment: environment) }
        let paths = SupportServices.paths(environment: environment)
        return live(paths: paths, secrets: CoreStack.secrets(paths: paths),
                    announcesDownloads: !SystemHooks.isDisabled(environment),
                    torrentAccess: .decide(environment: environment))
    }

    static func live(paths: AppPaths, secrets: any SecretStoring, announcesDownloads: Bool,
                     torrentAccess: TorrentAccess = .thisMacOnly) -> AppServices {
        let prompts = OwnerPrompts()
        let stack = CoreStack(paths: paths, secrets: secrets,
                              actions: LiveSystemActions(announcesDownloads: announcesDownloads), prompts: prompts,
                              conditions: LiveSystemConditions.observingWorkspace(),
                              feedConditions: LiveSystemConditions.observingWorkspace(), torrentAccess: torrentAccess)
        return AppServices(queue: LiveQueue(stack: stack), settings: stack.settings, stack: stack, prompts: prompts,
                           initialSettings: Settings(paths: paths))
    }

    private static func sample(environment: [String: String]) -> AppServices {
        let initial = Settings(paths: SupportServices.paths(environment: environment))
        let settings = SampleSettingsStore(initial)
        // Sample completed downloads get small real files, but only inside a development data directory.
        let overridden = environment[AppPaths.dataDirectoryVariable]?.isEmpty == false
        let sample = SampleQueue(settings: settings, writesPlaceholderFiles: overridden)
        return AppServices(queue: sample, settings: settings, sample: sample, initialSettings: initial)
    }
}
