import Foundation
import MacDMModels

/// Why a torrent has no usable files.
enum TorrentFilesProblem: Equatable, Sendable {
    /// Moved or deleted by somebody else.
    case missing
    /// "Check Files" found wrong data in a complete torrent.
    case damaged

    var message: String {
        switch self {
        case .missing: String(localized: "The files were moved or deleted. Show MacDM where they are, or download them again.")
        case .damaged: String(localized: "Some of the files are damaged. Download the damaged parts again, or show MacDM a good copy.")
        }
    }
}

extension Job {
    /// Where its files are. "Locate…" changes only the place of a finished torrent, not where it was saved to.
    var folder: String {
        guard status == .completed, let finalPath else { return destinationDirectory }
        return (finalPath as NSString).deletingLastPathComponent
    }

    var torrentFilesProblem: TorrentFilesProblem? {
        guard kind == .torrent else { return nil }
        if status == .failed { return lastError?.code == "filesMissing" ? .missing : nil }
        guard status == .completed else { return nil }
        return switch torrent?.seeding {
        case .stopped(.filesMissing): .missing
        case .stopped(.damaged): .damaged
        default: nil
        }
    }
}

extension AppModel {
    /// Changes the options of torrents one after another, each from what the queue has then, so that two
    /// changes made quickly after each other both count.
    func changeOptions(_ ids: [Job.ID], _ edit: @escaping @Sendable (inout TorrentOptions) -> Void) {
        let queue = queue
        optionChanges = Task { [previous = optionChanges] in
            await previous?.value
            for job in await queue.allJobs() where ids.contains(job.id) {
                guard let old = job.torrent?.options else { continue }
                var new = old
                edit(&new)
                new = new.normalised
                if new != old { await queue.update(job.id, .torrentOptions(new)) }
            }
        }
    }

    func forceStart(_ ids: [Job.ID], _ isForced: Bool) {
        let queue = queue
        // In turn with the other options: one of those that is on its way would put the old value back.
        optionChanges = Task { [previous = optionChanges] in
            await previous?.value
            await queue.forceStart(ids, isForced)
        }
    }

    // MARK: Files

    /// Runs what throws a `TorrentFilesError`, and says so when it fails. Returns whether it was done.
    @discardableResult
    func changeFiles(orSay title: String, _ work: @Sendable (any QueueFacade) async throws -> Void) async -> Bool {
        do {
            try await work(queue)
            return true
        } catch TorrentFilesError.cancelled {
            return false
        } catch {
            alert = AppAlert(title: title, detail: (error as? TorrentFilesError)?.advice ?? error.localizedDescription)
            return false
        }
    }

    /// "Set Location…"
    func chooseLocation(_ ids: [Job.ID]) async {
        guard let first = jobs(ids).first,
              let folder = await system.choose(FileChoice(
                kind: .folder, prompt: String(localized: "Move Here"), directory: first.folder)) else { return }
        for id in ids where !(await changeFiles(orSay: String(localized: "The files could not be moved")) { try await $0.moveTorrent(id, to: folder.plainPath) }) { return }
    }

    /// "Locate…"
    func locate(_ id: Job.ID) async {
        guard let job = boxes[id]?.row.job,
              let place = await system.choose(FileChoice(
                kind: .any, prompt: String(localized: "Locate"),
                message: String(localized: "Choose “\(job.name)”, or the folder it is in."), directory: job.folder)) else { return }
        await changeFiles(orSay: String(localized: "The files could not be used")) { try await $0.locateTorrent(id, at: place) }
    }

    /// Checking and moving both.
    func stopFileWork(_ ids: [Job.ID]) {
        let queue = queue
        Task {
            await queue.cancelRecheck(ids)
            for id in ids { await queue.cancelTorrentMove(id) }
        }
    }

    /// "Create Torrent…"
    func showCreateTorrent(_ source: URL? = nil) {
        detailsID = nil
        let form = CreateTorrentForm(queue: queue)
        form.source = source
        creation = form
    }
}

extension URL {
    /// Without a slash at the end.
    var plainPath: String {
        let path = path(percentEncoded: false)
        return path.count > 1 && path.hasSuffix("/") ? String(path.dropLast()) : path
    }
}

/// What an open panel asks for.
struct FileChoice: Equatable, Sendable {
    enum Kind: Sendable { case folder, file, any }
    var kind: Kind
    /// The title of the button. nil: "Open".
    var prompt: String?
    var message: String?
    /// Where it starts.
    var directory: String?
}
