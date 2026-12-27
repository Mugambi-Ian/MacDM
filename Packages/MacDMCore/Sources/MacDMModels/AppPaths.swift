import Foundation

/// Every location MacDM reads or writes outside the owner's download folders (spec/02 section 4).
/// Get one with `AppPaths.current()`; never build these paths by hand.
public struct AppPaths: Sendable, Equatable {
    public static let dataDirectoryVariable = "MACDM_DATA_DIR"
    public static let hyperDMDirectoryVariable = "MACDM_HYPERDM_DIR"
    /// Stands in for `~/Library/Application Support` when looking for browsers.
    public static let browserDirectoryVariable = "MACDM_BROWSER_DIR"
    /// Stands in for the home folder when looking for other download managers and torrent apps.
    public static let importHomeVariable = "MACDM_IMPORT_HOME"

    public var dataDirectory: URL
    public var hyperDMDirectory: URL
    /// `~/Downloads`, or a folder inside the data directory when that has been overridden, so that
    /// a development run never fills the owner's Downloads folder.
    public var defaultDownloadDirectory: URL

    public init(dataDirectory: URL, hyperDMDirectory: URL, defaultDownloadDirectory: URL) {
        self.dataDirectory = dataDirectory
        self.hyperDMDirectory = hyperDMDirectory
        self.defaultDownloadDirectory = defaultDownloadDirectory
    }

    /// `MACDM_DATA_DIR` is honoured in debug builds only (spec/12 section 4).
    public static func current(environment: [String: String] = ProcessInfo.processInfo.environment) -> AppPaths {
        #if DEBUG
        resolve(environment: environment, allowsDataOverride: true)
        #else
        resolve(environment: environment, allowsDataOverride: false)
        #endif
    }

    static func resolve(environment: [String: String], allowsDataOverride: Bool) -> AppPaths {
        func override(_ name: String) -> URL? {
            guard let path = environment[name], !path.isEmpty else { return nil }
            return URL(filePath: path, directoryHint: .isDirectory).absoluteURL
        }
        let support = URL.applicationSupportDirectory
        let data = allowsDataOverride ? override(dataDirectoryVariable) : nil
        return AppPaths(
            dataDirectory: data ?? support.appending(path: "MacDM", directoryHint: .isDirectory),
            hyperDMDirectory: override(hyperDMDirectoryVariable)
                ?? support.appending(path: "com.HyperDM.HDM", directoryHint: .isDirectory),
            defaultDownloadDirectory: data?.appending(path: "Downloads", directoryHint: .isDirectory)
                ?? URL.downloadsDirectory)
    }

    public var settingsFile: URL { file("settings.json") }
    public var jobsFile: URL { file("jobs.json") }
    public var jobsBackupFile: URL { file("jobs.json.bak") }
    public var resumeDirectory: URL { directory("resume") }
    public var mediaDirectory: URL { directory("media") }
    /// Metainfo and resume files of torrents (spec/13 section 4).
    public var torrentsDirectory: URL { directory("torrents") }
    /// `.torrent` files that are on their way to becoming a job.
    public var incomingTorrentsDirectory: URL { torrentsDirectory.appending(path: "incoming", directoryHint: .isDirectory) }
    public var feedsDirectory: URL { directory("feeds") }
    public var importDirectory: URL { directory("import") }
    public var webExtensionDirectory: URL { directory("WebExtension") }
    public var hostProfilesFile: URL { file("host-profiles.json") }
    public var secretsFile: URL { file("secrets.json") }
    public var captureTokenFile: URL { file("capture-token") }
    public var lockFile: URL { file("lock") }
    public var importReportFile: URL { importDirectory.appending(path: "hyperdm-report.json", directoryHint: .notDirectory) }
    public var importUnmappedFile: URL { importDirectory.appending(path: "hyperdm-unmapped.json", directoryHint: .notDirectory) }

    public func resumeFile(_ id: Job.ID) -> URL {
        resumeDirectory.appending(path: "\(id.uuidString).json", directoryHint: .notDirectory)
    }
    public func mediaDirectory(_ id: Job.ID) -> URL {
        mediaDirectory.appending(path: id.uuidString, directoryHint: .isDirectory)
    }
    public func feedItemsFile(_ id: Feed.ID) -> URL {
        feedsDirectory.appending(path: "\(id.uuidString).json", directoryHint: .notDirectory)
    }

    private func file(_ name: String) -> URL { dataDirectory.appending(path: name, directoryHint: .notDirectory) }
    private func directory(_ name: String) -> URL { dataDirectory.appending(path: name, directoryHint: .isDirectory) }
}
