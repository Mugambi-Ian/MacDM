import AppIntents
import Foundation
import UniformTypeIdentifiers

/// One download as Shortcuts sees it.
struct DownloadResult: TransientAppEntity {
    static let typeDisplayRepresentation: TypeDisplayRepresentation = "Download"

    @Property(title: "Job ID") var jobID: String
    @Property(title: "Name") var name: String

    init() {}

    init(_ added: IntentActions.Added) {
        jobID = added.id.uuidString
        name = added.name
    }

    var displayRepresentation: DisplayRepresentation { DisplayRepresentation(title: "\(name)") }
}

struct ActiveDownload: TransientAppEntity {
    static let typeDisplayRepresentation: TypeDisplayRepresentation = "Active Download"

    @Property(title: "Name") var name: String
    /// 0 to 1; empty while the size is unknown.
    @Property(title: "Fraction Done") var fraction: Double?
    @Property(title: "Bytes per Second") var bytesPerSecond: Double

    init() {}

    init(_ active: IntentActions.Active) {
        name = active.name
        fraction = active.fraction
        bytesPerSecond = active.bytesPerSecond
    }

    var displayRepresentation: DisplayRepresentation {
        DisplayRepresentation(title: "\(name)", subtitle: "\(Format.speed(bytesPerSecond))")
    }
}

extension IntentActions {
    /// Waits for the app, which the system may have just launched in the background.
    static func ready() async throws -> IntentActions {
        do {
            return IntentActions(model: try await CaptureHub.shared.readyModel())
        } catch is CaptureHub.NotReady {
            throw Failure.notReady
        }
    }
}

struct AddDownloadIntent: AppIntent {
    static let title: LocalizedStringResource = "Add Download"
    static let description = IntentDescription("Adds a link to the MacDM download list.")

    @Parameter(title: "URL") var url: URL
    @Parameter(title: "Folder", supportedContentTypes: [.folder]) var folder: IntentFile?
    @Parameter(title: "Start Paused", default: false) var startPaused: Bool

    static var parameterSummary: some ParameterSummary {
        Summary("Download \(\.$url)") {
            \.$folder
            \.$startPaused
        }
    }

    @MainActor
    func perform() async throws -> some IntentResult & ReturnsValue<DownloadResult> {
        // A temporary copy of a folder would take the download with it when removed.
        if let folder, folder.fileURL == nil || folder.removedOnCompletion { throw IntentActions.Failure.invalidFolder }
        let added = try await IntentActions.ready().add(url, folder: folder?.fileURL, startPaused: startPaused)
        return .result(value: DownloadResult(added))
    }
}

struct PauseAllDownloadsIntent: AppIntent {
    static let title: LocalizedStringResource = "Pause All Downloads"
    static let description = IntentDescription("Pauses every download in MacDM.")

    @MainActor
    func perform() async throws -> some IntentResult {
        try await IntentActions.ready().pauseAll()
        return .result()
    }
}

struct ResumeAllDownloadsIntent: AppIntent {
    static let title: LocalizedStringResource = "Resume All Downloads"
    static let description = IntentDescription("Resumes every paused download in MacDM.")

    @MainActor
    func perform() async throws -> some IntentResult {
        try await IntentActions.ready().resumeAll()
        return .result()
    }
}

struct GetActiveDownloadsIntent: AppIntent {
    static let title: LocalizedStringResource = "Get Active Downloads"
    static let description = IntentDescription("Lists the downloads in progress with their progress and speed.")

    @MainActor
    func perform() async throws -> some IntentResult & ReturnsValue<[ActiveDownload]> {
        let active = try await IntentActions.ready().activeDownloads()
        return .result(value: active.map(ActiveDownload.init))
    }
}
