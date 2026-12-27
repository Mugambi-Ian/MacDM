import Dispatch
import Foundation
import MacDMModels

/// A file in the watch folder that could not be added, and stays there.
public struct WatchFolderProblem: Sendable, Equatable {
    /// The name alone. nil: the folder itself cannot be read.
    public var fileName: String?
    public var error: JobError

    public init(fileName: String?, error: JobError) {
        self.fileName = fileName
        self.error = error
    }
}

/// Adds the `.torrent` files that appear in one folder (spec/13 section 20.14). Looks once at the start
/// and then whenever the folder changes. A file that is still being written is left until it rests.
actor WatchFolder {
    /// Between two looks at a file that has just changed.
    static let settling = Duration.seconds(1)
    /// Until the next try when the folder is not there: its volume may come back.
    static let retry = Duration.seconds(30)
    static let addedFolder = "Added"

    /// What tells one state of a file from another.
    private struct Signature: Equatable {
        var node: UInt64
        var size: Int64
        var seconds: Int
        var nanoseconds: Int
    }

    private let folder: String
    private let deletes: Bool
    private let clock: any Clock<Duration>
    private let add: @Sendable (URL) async -> AddOutcome
    private let report: @Sendable (WatchFolderProblem) -> Void
    private var source: (any DispatchSourceFileSystemObject)?
    private var timer: Task<Void, Never>?
    private var isStopped = false
    private var isScanning = false
    private var needsScan = false
    /// As seen at the last look.
    private var seen: [String: Signature] = [:]
    /// Could not be added, and has been reported.
    private var refused: [String: Signature] = [:]
    private var hasReportedFolder = false

    init(folder: String, deletes: Bool, clock: any Clock<Duration>, add: @escaping @Sendable (URL) async -> AddOutcome,
         report: @escaping @Sendable (WatchFolderProblem) -> Void) {
        self.folder = folder
        self.deletes = deletes
        self.clock = clock
        self.add = add
        self.report = report
    }

    func start() async { await scan() }

    func stop() {
        isStopped = true
        source?.cancel()
        source = nil
        timer?.cancel()
        timer = nil
    }

    /// False when the folder cannot be opened.
    private func watch() -> Bool {
        guard source == nil else { return true }
        let descriptor = open(folder, O_EVTONLY | O_DIRECTORY | O_CLOEXEC)
        guard descriptor >= 0 else { return false }
        let source = DispatchSource.makeFileSystemObjectSource(fileDescriptor: descriptor, eventMask: [.write, .delete, .rename, .revoke],
                                                               queue: .global(qos: .utility))
        source.setEventHandler { [weak self] in
            let isGone = !source.data.isDisjoint(with: [.delete, .rename, .revoke])
            Task { await self?.changed(isGone: isGone) }
        }
        source.setCancelHandler { close(descriptor) }
        self.source = source
        source.activate()
        return true
    }

    private func changed(isGone: Bool) async {
        if isGone {
            source?.cancel()
            source = nil
        }
        await scan()
    }

    private func scan(after delay: Duration) {
        timer?.cancel()
        timer = Task { [weak self, clock] in
            guard (try? await clock.sleep(for: delay)) != nil else { return }
            await self?.scan()
        }
    }

    private func scan() async {
        guard !isStopped else { return }
        guard !isScanning else { return needsScan = true }
        isScanning = true
        defer { isScanning = false }
        repeat {
            needsScan = false
            await look()
        } while needsScan && !isStopped
    }

    private func look() async {
        // Watched before it is read: what comes in between is an event.
        guard watch(), let names = try? FileManager.default.contentsOfDirectory(atPath: folder) else {
            source?.cancel()
            source = nil
            if !hasReportedFolder {
                hasReportedFolder = true
                report(WatchFolderProblem(fileName: nil, error: EngineError.destinationMissing(path: folder).jobError()))
            }
            return scan(after: Self.retry)
        }
        hasReportedFolder = false
        var now: [String: Signature] = [:]
        var isResting = true
        for name in names.sorted() where !name.hasPrefix(".") && name.lowercased().hasSuffix(".torrent") {
            guard !isStopped else { return }
            guard let signature = Self.signature(folder + "/" + name) else { continue }
            now[name] = signature
            guard refused[name] != signature else { continue }
            guard seen[name] == signature else {
                isResting = false
                continue
            }
            if await !take(name, signature) { isResting = false }
        }
        seen = now
        refused = refused.filter { now[$0.key] == $0.value }
        // A file that is changed in place is no event of the folder.
        if !isResting { scan(after: Self.settling) } else if !refused.isEmpty { scan(after: Self.retry) }
    }

    /// nil for anything but a regular file. Links are not followed.
    private static func signature(_ path: String) -> Signature? {
        var information = stat()
        guard lstat(path, &information) == 0, information.st_mode & S_IFMT == S_IFREG else { return nil }
        return Signature(node: information.st_ino, size: Int64(information.st_size), seconds: information.st_mtimespec.tv_sec,
                         nanoseconds: information.st_mtimespec.tv_nsec)
    }

    /// False when there is another file of that name by now, which has to be looked at.
    private func take(_ name: String, _ signature: Signature) async -> Bool {
        let url = URL(filePath: folder, directoryHint: .isDirectory).appending(path: name, directoryHint: .notDirectory)
        if case .rejected(let error) = await add(url) {
            refused[name] = signature
            report(WatchFolderProblem(fileName: name, error: error))
            return true
        }
        // Nobody has read that one.
        guard Self.signature(folder + "/" + name) == signature else { return false }
        guard !putAway(name) else { return true }
        // It would be added again and again.
        refused[name] = signature
        report(WatchFolderProblem(fileName: name, error: EngineError.permissionDenied(path: folder).jobError()))
        return true
    }

    private func putAway(_ name: String) -> Bool {
        let path = folder + "/" + name
        if deletes { return unlink(path) == 0 }
        let added = folder + "/" + Self.addedFolder
        guard mkdir(added, 0o755) == 0 || errno == EEXIST else { return false }
        // Not through a link, which can lead anywhere.
        var information = stat()
        guard lstat(added, &information) == 0, information.st_mode & S_IFMT == S_IFDIR else { return false }
        for _ in 0..<20 {
            let target = FileName.deduplicated(name, in: URL(filePath: added, directoryHint: .isDirectory))
            if renamex_np(path, added + "/" + target, UInt32(RENAME_EXCL)) == 0 { return true }
            if errno == ENOTSUP { return rename(path, added + "/" + target) == 0 }
            guard errno == EEXIST else { return false }
        }
        return false
    }
}

// MARK: - In the queue

extension QueueController {
    /// Files that could not be added from the watch folder, each once. Every call returns its own stream.
    public func watchFolderProblems() -> AsyncStream<WatchFolderProblem> {
        let (stream, continuation) = AsyncStream<WatchFolderProblem>.makeStream(bufferingPolicy: .bufferingNewest(100))
        let key = UUID()
        watchFolderListeners[key] = continuation
        continuation.onTermination = { [weak self] _ in Task { await self?.stopListening(key) } }
        return stream
    }

    private func stopListening(_ key: UUID) { watchFolderListeners[key] = nil }

    /// Follows the settings.
    func updateWatchFolder() {
        let wanted = torrents == nil || isShutDown || !settings.torrentWatchFolder.hasPrefix("/") ? nil
            : WatchFolderChoice(folder: settings.torrentWatchFolder, deletes: settings.torrentWatchFolderDeletes)
        guard wanted != watchFolder?.choice else { return }
        if let old = watchFolder?.folder { Task { await old.stop() } }
        watchFolder = nil
        guard let wanted else { return }
        let folder = WatchFolder(folder: wanted.folder, deletes: wanted.deletes, clock: clock) { [weak self] file in
            await self?.addWatched(file) ?? .rejected(.torrentsUnavailable)
        } report: { [weak self] problem in
            Task { await self?.report(problem) }
        }
        watchFolder = (wanted, folder)
        Task { await folder.start() }
    }

    private func addWatched(_ file: URL) async -> AddOutcome {
        guard !isShutDown else { return .rejected(.torrentsUnavailable) }
        return await submit([JobDraft(url: file, origin: .manual, kind: .torrent)]).first ?? .rejected(.torrentsUnavailable)
    }

    private func report(_ problem: WatchFolderProblem) {
        guard !isShutDown else { return }
        for listener in watchFolderListeners.values { listener.yield(problem) }
    }
}

struct WatchFolderChoice: Equatable {
    var folder: String
    var deletes: Bool
}
