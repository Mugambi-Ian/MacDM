import Foundation
import MacDMModels

/// Stage 3, spec/09 section 4: chooses the folder that the finalise stage moves the file into.
struct SortStage: PipelineStage {
    let stage = PostStage.sorting

    /// A member of an archive set follows the others even when sorting is off, in case it was on
    /// when they finished.
    func isNeeded(_ context: PostContext) -> Bool {
        context.settings.sortIntoCategoryFolders || context.job.archiveSetID != nil
    }

    func run(_ context: inout PostContext) async throws {
        let destination = context.targetDirectory
        if let folder = await setFolder(context) {
            context.targetDirectory = folder
            return
        }
        // Any other folder was picked by the owner for this download, and is left as picked.
        guard context.settings.sortIntoCategoryFolders,
              Self.sameDirectory(destination, URL(filePath: context.settings.downloadDirectory, directoryHint: .isDirectory))
        else { return }
        // The volumes of a set stay together whatever each one was categorised as.
        let category: Category = context.job.archiveSetID == nil ? context.job.category : .archives
        context.targetDirectory = destination.appending(path: category.folderName, directoryHint: .isDirectory)
    }

    /// Where an earlier member of the set went: the destination or one of its category folders.
    private func setFolder(_ context: PostContext) async -> URL? {
        guard let setID = context.job.archiveSetID else { return nil }
        let destination = context.targetDirectory
        let allowed = [destination] + Category.allCases.map {
            destination.appending(path: $0.folderName, directoryHint: .isDirectory)
        }
        for other in await context.environment.allJobs()
        where other.id != context.job.id && other.archiveSetID == setID {
            guard let path = other.finalPath, FileManager.default.fileExists(atPath: path) else { continue }
            let parent = URL(filePath: path).deletingLastPathComponent()
            if let folder = allowed.first(where: { Self.sameDirectory($0, parent) }) { return folder }
        }
        return nil
    }

    /// The same folder on disk, whatever the spelling: symbolic links and letter case included.
    static func sameDirectory(_ a: URL, _ b: URL) -> Bool {
        var first = stat()
        var second = stat()
        if stat(a.path(percentEncoded: false), &first) == 0, stat(b.path(percentEncoded: false), &second) == 0 {
            return first.st_dev == second.st_dev && first.st_ino == second.st_ino
        }
        return a.standardizedFileURL.pathComponents == b.standardizedFileURL.pathComponents
    }
}
