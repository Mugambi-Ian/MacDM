import Foundation
import MacDMModels
import MacDMTorrent

/// Turns an entry of another app into a job, by what is on the disk. Looks only: nothing is made.
struct OtherAppResolver {
    /// Most of a list is in a few folders, so each is looked at once.
    final class Places {
        /// The other apps' own folders, and MacDM's.
        private let forbidden: ForbiddenPlaces
        private var known: [String: Bool] = [:]
        /// Whether `folder` is one of them, is inside one, or has one inside.
        func overlaps(_ folder: String) -> Bool { forbidden.contains(folder) || forbidden.isAround(folder) }

        init(_ folders: [URL]) { forbidden = ForbiddenPlaces(folders) }

        func contains(_ directory: String) -> Bool {
            if let known = known[directory] { return known }
            let result = forbidden.contains(directory)
            if known.count < 10_000 { known[directory] = result }
            return result
        }
    }

    var app: OtherApp
    var downloadDirectory: String
    var forbidden: Places
    var now: Date

    /// Files of an unfinished torrent that MacDM can take a copy of.
    struct Partial {
        /// Below the folder of the torrent; empty for a torrent of one file.
        var files: [(source: String, path: [String])]
        var bytes: Int64
    }

    struct Found {
        var kind: OtherAppDownloadKind
        /// Without an address when it has to be saved first.
        var job: Job
        var torrent: (description: TorrentDescription, data: Data)?
        var partial: Partial?
    }

    func resolve(_ entry: AppEntry) throws(LeftOut) -> Found {
        switch entry {
        case .leftOut(let reason): throw LeftOut(reason: reason)
        case .link(let link): resolve(link)
        case .torrent(let torrent): try resolve(torrent)
        }
    }

    struct LeftOut: Error { var reason: OtherAppLeftOutReason }

    /// Where it is to be downloaded, and whether that is where the app has it.
    private func destination(_ directory: String?) -> String {
        guard let directory, !forbidden.contains(directory) else { return downloadDirectory }
        var info = stat()
        // Not there yet, or on a disk that is away: it stays, and a start says so. A file is no folder.
        guard stat(directory, &info) != 0 || info.st_mode & S_IFMT == S_IFDIR else { return downloadDirectory }
        return directory
    }

    // MARK: Links

    private func resolve(_ link: LinkEntry) -> Found {
        let url = link.links[0]
        let addressName = url.lastPathComponent == "/" ? "" : url.lastPathComponent
        // `out` can have folders in it. A slash in the name of a link is only a character of it.
        let parts = link.name.map { $0.split(separator: "/", omittingEmptySubsequences: true).map(String.init) } ?? [addressName]
        let isSafe = !parts.isEmpty && parts.allSatisfy(\.isPlainFileName) && link.name?.hasPrefix("/") != true
        let folder = ([link.directory].compactMap { $0 } + (isSafe ? parts.dropLast() : [])).joined(separator: "/")
        let directory = link.directory == nil ? downloadDirectory : destination(folder)
        var job = Job(
            name: FileName.sanitise(parts.last ?? addressName), explicitName: link.name != nil && isSafe, sources: link.links.map { Source(url: $0) },
            destinationDirectory: directory, status: .paused, request: RequestContext(referer: link.referrer, userAgent: link.userAgent),
            expectedSHA256: link.sha256, origin: .otherApp(name: app.name), createdAt: now.roundedToMilliseconds)
        guard isSafe, !link.isPaused, link.directory != nil, directory == folder, let last = parts.last else { return Found(kind: .unfinished, job: job) }
        let path = directory + "/" + last
        var info = stat()
        guard lstat(path + AriaReader.controlSuffix, &info) != 0, let file = Self.file(path), file.size > 0, hasRested(file.modified)
        else { return Found(kind: .unfinished, job: job) }
        job.status = .completed
        job.finalPath = path
        (job.totalBytes, job.receivedBytes) = (file.size, file.size)
        job.completedAt = file.modified.roundedToMilliseconds
        return Found(kind: .finished, job: job)
    }

    /// Whether aria2 would have written its own record of a file by now, if it were still at work on
    /// it. A clock that was set back says nothing.
    private func hasRested(_ modified: Date) -> Bool { now.timeIntervalSince(modified) >= AriaReader.recordInterval }

    private static func file(_ path: String) -> (size: Int64, modified: Date)? {
        var info = stat()
        guard lstat(path, &info) == 0, info.st_mode & S_IFMT == S_IFREG else { return nil }
        return (info.st_size, Date(timeIntervalSince1970: Double(info.st_mtimespec.tv_sec)))
    }

    // MARK: Torrents

    private func resolve(_ entry: TorrentEntry) throws(LeftOut) -> Found {
        let created = (entry.added ?? entry.completed ?? now).roundedToMilliseconds
        func job(_ name: String, _ sources: [Source], _ state: TorrentState) -> Job {
            Job(kind: .torrent, name: name, sources: sources, destinationDirectory: destination(entry.directory),
                totalBytes: state.metadataComplete ? state.wantedBytes : nil, status: .paused, category: state.category(named: name),
                origin: .otherApp(name: app.name), torrent: state, createdAt: created)
        }
        switch entry.source {
        case .magnet(let text):
            guard let magnet = try? MagnetDescription(text) else { throw LeftOut(reason: .noTorrent) }
            return Found(kind: .unfinishedTorrent, job: job(magnet.name, [Source(url: magnet.url)], magnet.state))
        case .file(let path):
            guard let data = try? ReadOnlyFile(path: path).readAll(limit: AppFiles.torrentLimit), let torrent = try? TorrentDescription(data)
            else { throw LeftOut(reason: .noTorrent) }
            var state = torrent.state
            state.uploadedBytes = entry.uploaded
            if !entry.trackers.isEmpty { state.trackers = entry.trackers }
            if !entry.webSeeds.isEmpty { state.webSeeds = entry.webSeeds }
            choose(&state, entry, torrent)
            return place(entry, torrent, data, job(torrent.name, [], state))
        }
    }

    /// Which files are wanted.
    private func choose(_ state: inout TorrentState, _ entry: TorrentEntry, _ torrent: TorrentDescription) {
        var files = state.files
        for (position, file) in torrent.files.enumerated() {
            files[position].wanted = !(entry.unwanted.indices.contains(file.index) ? entry.unwanted[file.index] : entry.isRestUnwanted)
            if entry.priorities.indices.contains(file.index) { files[position].priority = entry.priorities[file.index] }
        }
        // MacDM has no torrent of which nothing is wanted.
        if files.contains(where: \.wanted) { state.files = files }
    }

    /// Where the app has one file of a torrent.
    private struct Present {
        var directory: String
        /// Below `directory`, with the folder of the torrent.
        var path: [String]
        var size: Int64
        /// Under its own name rather than that of an unfinished file.
        var isNamed: Bool
        var full: String { directory + "/" + path.joined(separator: "/") }
    }

    private func place(_ entry: TorrentEntry, _ torrent: TorrentDescription, _ data: Data, _ job: Job) -> Found {
        var job = job
        guard let state = job.torrent else { return Found(kind: .unfinishedTorrent, job: job) }
        var directories: [String] = []
        for directory in [entry.directory].compactMap({ $0 }) + entry.otherDirectories where !directories.contains(directory) { directories.append(directory) }

        let renamed = torrent.files.map { Self.renamed(entry.paths, $0.index) }
        let present = torrent.files.indices.map { find(torrent, $0, renamed[$0], in: directories, suffix: entry.suffix) }
        let wanted = state.files.indices.filter { state.files[$0].wanted }
        let isComplete = wanted.allSatisfy { index in
            guard let file = present[index], file.isNamed, file.size == torrent.files[index].length else { return false }
            return isClaimed(torrent, index, entry.progress, hasControlFile: entry.controlSuffix != nil)
        }
        if isComplete, let whole = whole(torrent, wanted, present, renamed), !forbidden.contains((whole.path as NSString).deletingLastPathComponent), torrent.isSingleFile || !forbidden.overlaps(whole.path),
           entry.controlSuffix.map({ Self.exists(whole.path + $0) }) != true,
           entry.controlSuffix == nil || wanted.allSatisfy({ index in present[index].flatMap { Self.file($0.full) }.map { hasRested($0.modified) } == true }) {
            for (index, name) in whole.names.enumerated() where !torrent.isSingleFile { job.torrent?.files[index].path = name }
            let name = (whole.path as NSString).lastPathComponent
            job.name = name
            job.explicitName = true
            job.destinationDirectory = (whole.path as NSString).deletingLastPathComponent
            job.finalPath = whole.path
            job.torrent?.path = whole.path
            // Until the owner says so: the other app may still be seeding them.
            job.torrent?.seeding = .stopped(.byOwner)
            job.status = .completed
            job.receivedBytes = state.wantedBytes
            job.startedAt = job.createdAt
            job.completedAt = (entry.completed ?? job.createdAt).roundedToMilliseconds
            return Found(kind: .finishedTorrent, job: job, torrent: (torrent, data))
        }

        // Renamed as in the app, or not at all when two would be in one place.
        var names = state.files.map(\.path)
        if !torrent.isSingleFile {
            for (index, path) in renamed.enumerated() { if let path, path.count > 1 { names[index] = Array(path.dropFirst()) } }
            if !Self.areApart(names) { names = state.files.map(\.path) }
            for index in names.indices { job.torrent?.files[index].path = names[index] }
        }
        let roots = Set(renamed.map { $0.flatMap { torrent.isSingleFile ? $0.last : $0.count > 1 ? $0.first : nil } })
        if roots.count == 1, let root = roots.first ?? nil, root != torrent.rawName {
            job.name = FileName.sanitise(root)
            job.explicitName = true
        }
        var partial: Partial?
        if case .nothing = entry.progress {} else {
            let files = wanted.compactMap { index in present[index].flatMap { $0.size > 0 ? ($0.full, torrent.isSingleFile ? [] : names[index]) : nil } }
            if !files.isEmpty { partial = Partial(files: files, bytes: wanted.reduce(0) { $0 + min(present[$1]?.size ?? 0, torrent.files[$1].length) }) }
        }
        return Found(kind: .unfinishedTorrent, job: job, torrent: (torrent, data), partial: partial)
    }

    /// Whether the app says that it has the whole of a file.
    private func isClaimed(_ torrent: TorrentDescription, _ index: Int, _ progress: TorrentEntry.Progress, hasControlFile: Bool) -> Bool {
        let file = torrent.files[index]
        switch progress {
        case .everything: return true
        case .nothing: return false
        // aria2 tells only by the file next to it, which is looked for later.
        case .unknown: return hasControlFile
        case .pieces(let pieces):
            return torrent.covers(file, unit: torrent.state.pieceLength) { $0 < pieces.count && pieces[pieces.startIndex + $0] & 1 != 0 }
        case .blocks(let bits):
            return torrent.covers(file, unit: 16 * 1024) { $0 / 8 < bits.count && bits[bits.startIndex + $0 / 8] & (0x80 >> UInt8($0 % 8)) != 0 }
        }
    }

    /// The file or folder that holds everything that is wanted, and the names below it. nil when the
    /// files have no folder of their own: that would be a folder with other things in it.
    private func whole(_ torrent: TorrentDescription, _ wanted: [Int], _ present: [Present?], _ renamed: [[String]?]) -> (path: String, names: [[String]])? {
        guard let first = wanted.first.flatMap({ present[$0] }) else { return nil }
        if torrent.isSingleFile { return (first.full, []) }
        guard let root = first.path.first else { return nil }
        var folders: Set<String> = []
        for index in wanted {
            guard let file = present[index], file.directory == first.directory, file.path.count > 1, file.path[0] == root else { return nil }
            // MacDM follows no symbolic links below the folder of a download.
            var folder = file.directory
            for name in file.path.dropLast() {
                folder += "/" + name
                guard folders.insert(folder).inserted else { continue }
                var info = stat()
                guard lstat(folder, &info) == 0, info.st_mode & S_IFMT == S_IFDIR else { return nil }
            }
        }
        let names = torrent.files.indices.map { index -> [String] in
            // One that is not complete, which nobody wants here, is called what it will be called.
            if let path = present[index].flatMap({ $0.isNamed ? $0.path : nil }) ?? renamed[index], path.count > 1, path[0] == root { return Array(path.dropFirst()) }
            return torrent.files[index].rawPath
        }
        guard Self.areApart(names) else { return nil }
        return (first.directory + "/" + root, names)
    }

    private func find(_ torrent: TorrentDescription, _ index: Int, _ renamed: [String]?, in directories: [String], suffix: String) -> Present? {
        let own = torrent.state.files[index].path
        var paths: [[String]] = [renamed].compactMap { $0 }
        for path in torrent.isSingleFile ? [[torrent.rawName], [torrent.name]] : [[torrent.rawName] + torrent.files[index].rawPath, [torrent.name] + own]
        where !paths.contains(path) { paths.append(path) }
        for directory in directories {
            for path in paths {
                let place = directory + "/" + path.joined(separator: "/")
                if let file = Self.file(place) { return Present(directory: directory, path: path, size: file.size, isNamed: true) }
                if !suffix.isEmpty, let file = Self.file(place + suffix) {
                    return Present(directory: directory, path: path.dropLast() + [(path.last ?? "") + suffix], size: file.size, isNamed: false)
                }
            }
        }
        return nil
    }

    /// Whether no two are in one place, and none is a file where another needs a folder.
    private static func areApart(_ names: [[String]]) -> Bool {
        // NUL is in no name and comes before everything else, so what is inside a folder follows it at once.
        let keys = names.map { Array($0.joined(separator: "\0").lowercased().precomposedStringWithCanonicalMapping.utf8) }.sorted { $0.lexicographicallyPrecedes($1) }
        return zip(keys, keys.dropFirst()).allSatisfy { !$1.starts(with: $0) || ($1.count > $0.count && $1[$0.count] != 0) }
    }

    /// nil when it was not renamed, or to somewhere outside its folder.
    private static func renamed(_ paths: [String], _ index: Int) -> [String]? {
        guard paths.indices.contains(index), !paths[index].isEmpty, paths[index].utf8.count <= 1_024 else { return nil }
        let parts = paths[index].split(separator: "/", omittingEmptySubsequences: false).map(String.init)
        return parts.allSatisfy { $0.isPlainFileName && $0.utf8.count <= 255 } ? parts : nil
    }

    private static func exists(_ path: String) -> Bool {
        var info = stat()
        return lstat(path, &info) == 0
    }
}
