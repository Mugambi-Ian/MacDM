import Foundation
import MacDMModels

// Names and folders in the tree (spec/05 section 2.4): "Rename…", "Move To…", "New Folder…",
// "Rename Folder…", and rows dropped on a folder.
extension AppModel {
    /// The folder rows among these rows of the table.
    func folderRows(in rows: Set<UUID>) -> [FolderBox] {
        rows.compactMap { folders[$0] }.sorted { $0.path < $1.path }
    }

    /// Where File > New Folder… makes one: in the selected folder, in the folder of the selected
    /// downloads when they share one, or in the only folder at the top. nil in the list.
    var folderForNewFolder: String? {
        guard listStyle == .tree, sidebar.showsDownloads else { return nil }
        let chosen = folderRows(in: tableSelection)
        if chosen.count == 1 { return chosen[0].path }
        let places = Set(jobs(Array(selection)).map(FolderTree.directory(of:)))
        if chosen.isEmpty, places.count == 1 { return places.first }
        return chosen.isEmpty && places.isEmpty && tree.count == 1 ? tree[0].path : nil
    }

    func askForNewFolder(in path: String) {
        detailsID = nil
        prompt = Prompt(kind: .newFolder, ids: [], folder: path)
    }

    func askToRenameFolder(_ path: String) {
        detailsID = nil
        prompt = Prompt(kind: .renameFolder, ids: [], folder: path)
    }

    func showFolder(_ path: String) {
        system.reveal([URL(filePath: path, directoryHint: .isDirectory)])
    }

    /// "New Folder…": a real folder on disk, in the folder of the row.
    func makeFolder(in parent: String, named name: String) async {
        guard let made = await files(orSay: String(localized: "The folder could not be made"), { try await $0.createFolder(in: parent, named: name) }) else { return }
        openFolder(parent)
        noteFolder(made)
        tableSelection = [FolderTree.id(ofFolder: made)]
    }

    /// "Rename Folder…": the folder on disk with all that is in it; the downloads in it follow.
    func renameFolder(_ path: String, to name: String) async {
        let inside = boxes.values.filter { FolderPath.isInside(FolderTree.directory(of: $0.row.job), path) }
        guard !isExtracting(inside.map(\.id)) else { return }
        let wasSelected = tableSelection.contains(FolderTree.id(ofFolder: path))
        guard let new = await files(orSay: String(localized: "The folder could not be renamed"), { try await $0.renameFolder(path, to: name) }),
              new != path else { return }
        folderRenamed(from: path, to: new)
        if wasSelected { tableSelection = [FolderTree.id(ofFolder: new)] }
        // Whether the files are where the list says is looked at again now, not in half a minute.
        await checkFiles()
    }

    /// "Rename…" of one download.
    func rename(_ id: Job.ID, to name: String) async {
        guard let job = boxes[id]?.row.job, !isExtracting([id]) else { return }
        await changeFiles(orSay: String(localized: "“\(job.name)” could not be renamed")) { try await $0.rename(id, to: name) }
    }

    /// "Move To…", and rows dropped on a folder of the tree. Stops at the first that cannot be moved.
    func move(_ ids: [Job.ID], into folder: String) async {
        let moving = jobs(orderedIDs(Set(ids))).filter { FolderTree.directory(of: $0) != FolderTree.clean(folder) }
        guard !moving.isEmpty, !isExtracting(moving.map(\.id)) else { return }
        for job in moving {
            let isMoved = await changeFiles(orSay: String(localized: "“\(job.name)” could not be moved")) { try await $0.relocate(job.id, to: folder) }
            if !isMoved { return }
        }
        openFolder(FolderTree.clean(folder))
    }

    /// nil when it could not be done, which the owner has been told then.
    private func files<T: Sendable>(orSay title: String, _ work: @Sendable (any QueueFacade) async throws -> T) async -> T? {
        do {
            return try await work(queue)
        } catch TorrentFilesError.cancelled {
            return nil
        } catch {
            alert = AppAlert(title: title, detail: (error as? TorrentFilesError)?.advice ?? error.localizedDescription)
            return nil
        }
    }

    /// An archive that is being read, part by part, keeps its name and its place until that is over.
    private func isExtracting(_ ids: [Job.ID]) -> Bool {
        guard let busy = ids.first(where: { extractions[$0] != nil }), let name = boxes[busy]?.row.job.name else { return false }
        alert = AppAlert(title: String(localized: "“\(name)” is being extracted"),
                         detail: String(localized: "Wait until that is done, or stop the extraction, and then try again."))
        return true
    }
}
