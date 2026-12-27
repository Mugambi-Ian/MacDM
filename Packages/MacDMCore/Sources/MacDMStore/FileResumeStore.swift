import Foundation
import MacDMModels

/// `resume/<jobID>.json`.
public final class FileResumeStore: ResumeStoring {
    private static let sizeLimit = 16 * 1024 * 1024
    private static let orphanAge: TimeInterval = 30 * 24 * 60 * 60
    private let paths: AppPaths

    public init(paths: AppPaths) { self.paths = paths }

    /// nil when there is no sidecar. A damaged one, one for another job, or one written by a newer
    /// version throws; the file is left as it is.
    public func load(_ id: Job.ID) throws -> ResumeState? {
        guard let data = try StoreFiles.read(paths.resumeFile(id), limit: Self.sizeLimit) else { return nil }
        let state = try MacDMJSON.decoder().decode(ResumeState.self, from: data)
        guard state.version <= ResumeState.currentVersion else { throw StoreError.newerVersion(state.version) }
        guard state.jobID == id else { throw StoreError.wrongJob }
        return state
    }

    public func save(_ state: ResumeState) throws {
        try StoreFiles.prepare(paths.resumeDirectory, in: paths)
        try AtomicFile.write(MacDMJSON.encoder().encode(state), to: paths.resumeFile(state.jobID), permissions: 0o600)
    }

    public func delete(_ id: Job.ID) {
        do {
            try FileManager.default.removeItem(at: paths.resumeFile(id))
        } catch let error as CocoaError where error.code == .fileNoSuchFile {
        } catch {
            StoreFiles.log.error("Could not delete a resume file: \(error, privacy: .private)")
        }
    }

    /// Deletes sidecars older than 30 days that belong to no job in `known`.
    public func deleteOrphans(keeping known: Set<Job.ID>, now: Date = .now) throws {
        let directory = paths.resumeDirectory
        guard FileManager.default.fileExists(atPath: directory.path(percentEncoded: false)) else { return }
        let files = try FileManager.default.contentsOfDirectory(
            at: directory, includingPropertiesForKeys: [.contentModificationDateKey])
        for file in files {
            // `<uuid>.json`, or a temporary left beside one. Other files are not ours to delete.
            let name = file.lastPathComponent
            guard let id = UUID(uuidString: String(name.prefix(36))),
                  name.dropFirst(36) == ".json" || name.dropFirst(36).hasPrefix(".json.tmp-"),
                  !known.contains(id),
                  let modified = try file.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate,
                  now.timeIntervalSince(modified) > Self.orphanAge
            else { continue }
            try FileManager.default.removeItem(at: file)
        }
    }
}
