import Foundation
import MacDMModels

/// What the App Intents do, apart from the framework, so that it runs against any queue.
@MainActor
struct IntentActions {
    let model: AppModel

    enum Failure: Error, Equatable, CustomLocalizedStringResourceConvertible {
        case invalidLink, invalidFolder, notReady
        case rejected(String)

        var localizedStringResource: LocalizedStringResource {
            switch self {
            case .invalidLink: "That is not a download link MacDM accepts."
            case .invalidFolder: "Choose an existing folder."
            case .notReady: "MacDM did not finish starting."
            case .rejected(let message): "\(message)"
            }
        }
    }

    struct Added: Equatable {
        var id: Job.ID
        var name: String
        /// The link was already listed, so nothing new was added.
        var existing = false
    }

    struct Active: Equatable {
        var id: Job.ID
        var name: String
        /// nil while the size is unknown.
        var fraction: Double?
        var bytesPerSecond: Double
    }

    /// The same link rules as the URL scheme.
    func add(_ url: URL, folder: URL? = nil, startPaused: Bool = false) async throws -> Added {
        guard let target = MacDMLink.target(url.absoluteString) else { throw Failure.invalidLink }
        let directory = try folder.map(Self.directory)
        let draft = JobDraft(url: target, origin: .shortcut,
                             destinationDirectory: directory == model.settings.downloadDirectory ? nil : directory,
                             startPaused: startPaused)
        let id: Job.ID
        var existing = false
        switch await model.queue.submit([draft]).first {
        case .added(let new): id = new
        case .duplicate(let old), .duplicateCompleted(let old): (id, existing) = (old, true)
        case .rejected(let error): throw Failure.rejected(error.message)
        case nil: throw Failure.notReady
        }
        let name = await model.queue.allJobs().first { $0.id == id }?.name
        return Added(id: id, name: name ?? target.lastPathComponent, existing: existing)
    }

    private static func directory(_ folder: URL) throws -> String {
        var isDirectory: ObjCBool = false
        let path = folder.standardizedFileURL.path(percentEncoded: false)
        guard folder.isFileURL, FileManager.default.fileExists(atPath: path, isDirectory: &isDirectory),
              isDirectory.boolValue else { throw Failure.invalidFolder }
        return path.count > 1 && path.hasSuffix("/") ? String(path.dropLast()) : path
    }

    func pauseAll() async { await model.queue.pauseAll() }
    func resumeAll() async { await model.queue.resumeAll() }

    /// The downloads the sidebar calls active, in queue order.
    func activeDownloads() async -> [Active] {
        await model.queue.allJobs()
            .filter(SidebarItem.active.contains)
            .sorted(by: TableSort.startsBefore)
            .map { job in
                let row = model.boxes[job.id]?.row ?? JobRow(job: job)
                return Active(id: job.id, name: job.name, fraction: row.fraction, bytesPerSecond: row.speed ?? 0)
            }
    }
}
