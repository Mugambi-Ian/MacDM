import Dispatch
import Foundation
import MacDMEngine
import MacDMModels
import Synchronization

/// `get` and `resume`: the engine without the app. The sidecar lives next to the part file as
/// `<part file>.json` and is deleted once the file has its final name.
enum DownloadCommand {
    static func get(_ options: GetOptions) async -> Int32 {
        var secrets: JobSecrets?
        let (url, authorization) = options.url.separatingUserInfo()
        if let authorization { secrets = JobSecrets(authorization: authorization) }
        let directory = URL(filePath: options.outputDirectory, directoryHint: .isDirectory).standardizedFileURL.path(percentEncoded: false)
        let request = JobRequest(
            sources: [Source(url: url)] + options.mirrors.map { Source(url: $0, role: .mirror) },
            destinationDirectory: directory, connectionPolicy: options.connections, speedLimit: options.limit,
            inlineSecrets: secrets ?? JobSecrets())
        return await run(request, resume: nil, json: options.jsonProgress)
    }

    static func resume(sidecar: String) async -> Int32 {
        let state: ResumeState
        do { state = try SidecarStore.read(URL(filePath: sidecar)) } catch {
            report("cannot read the sidecar: \(error.localizedDescription)")
            return EXIT_FAILURE
        }
        let part = URL(filePath: state.partPath)
        let request = JobRequest(
            jobID: state.jobID, name: finalName(state.partPath), explicitName: true,
            sources: state.sources.enumerated().map { Source(url: $1.originalURL, role: $0 == 0 ? .primary : .mirror) },
            destinationDirectory: part.deletingLastPathComponent().path(percentEncoded: false), inlineSecrets: JobSecrets())
        return await run(request, resume: state, json: false)
    }

    private static func run(_ request: JobRequest, resume: ResumeState?, json: Bool) async -> Int32 {
        let store = SidecarStore()
        let engine = DownloadEngine(environment: EngineEnvironment(
            resumeStore: store, secrets: NoSecrets(), hostProfiles: NoProfiles(), settings: { EngineSettings() }))

        // Control-C pauses, so that `resume` can continue.
        signal(SIGINT, SIG_IGN)
        let interrupt = DispatchSource.makeSignalSource(signal: SIGINT)
        interrupt.setEventHandler { Task { await engine.pause(request.jobID) } }
        interrupt.resume()
        defer { interrupt.cancel() }

        var name = request.name
        for await event in await engine.start(request, resume: resume) {
            switch event {
            case .probed(let probe):
                if !request.explicitName { name = probe.fileName }
                report("\(name), \(probe.total.map { "\($0) bytes" } ?? "unknown size")")
            case .progress(let progress):
                if json { printLine(progress) } else { showProgress(progress) }
            case .warning(let warning): report(warning.message)
            // `.metadata` belongs to torrents; the HTTP engine never sends it.
            case .sourceChanged, .merging, .metadata: break
            case .paused(let state):
                report("paused. Continue with: macdm-cli resume \"\(SidecarStore.path(state.partPath))\"")
                return EXIT_FAILURE
            case .failed(let error, let state):
                report(error.message() + (error.detail.map { " (\($0))" } ?? ""))
                if let state { report("saved progress: \(SidecarStore.path(state.partPath))") }
                return EXIT_FAILURE
            case .finished(let file):
                do {
                    let path = try finalise(file.partPath, name: name)
                    store.delete(request.jobID)
                    print(path)
                    return EXIT_SUCCESS
                } catch {
                    report("the file is complete but could not be renamed: \(file.partPath)")
                    return EXIT_FAILURE
                }
            }
        }
        return EXIT_FAILURE
    }

    /// Never replaces an existing file.
    private static func finalise(_ partPath: String, name: String) throws -> String {
        let directory = URL(filePath: partPath).deletingLastPathComponent()
        while true {
            let free = FileName.deduplicated(name, in: directory)
            let path = directory.appending(path: free, directoryHint: .notDirectory).path(percentEncoded: false)
            if renamex_np(partPath, path, UInt32(RENAME_EXCL)) == 0 { return path }
            guard errno == EEXIST else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        }
    }

    private static func finalName(_ partPath: String) -> String {
        let name = URL(filePath: partPath).lastPathComponent
        return name.hasSuffix(FileName.partSuffix) ? String(name.dropLast(FileName.partSuffix.count)) : name
    }

    private struct ProgressLine: Encodable {
        var received: Int64
        var total: Int64?
        var bytesPerSecond: Int64
        var connections: Int
        var segments: Int
        var resumable: Bool
    }

    private static func printLine(_ progress: JobProgress) {
        let line = ProgressLine(received: progress.received, total: progress.total, bytesPerSecond: Int64(progress.bytesPerSecond),
                                connections: progress.connectionsActive, segments: progress.segments.count, resumable: progress.resumable)
        guard var data = try? MacDMJSON.encoder().encode(line) else { return }
        data.append(UInt8(ascii: "\n"))
        FileHandle.standardOutput.write(data)
    }

    private static func showProgress(_ progress: JobProgress) {
        guard isatty(STDERR_FILENO) == 1 else { return }
        let percent = progress.fraction.map { "\(Int($0 * 100))%" } ?? "\(progress.received) bytes"
        let speed = Int64(progress.bytesPerSecond).formatted(.byteCount(style: .file))
        FileHandle.standardError.write(Data("\r\u{1B}[K\(percent)  \(speed)/s  \(progress.connectionsActive) connections".utf8))
    }

    private static func report(_ text: String) {
        FileHandle.standardError.write(Data(((isatty(STDERR_FILENO) == 1 ? "\r\u{1B}[K" : "") + text + "\n").utf8))
    }
}

/// `<part file>.json`, found again through the state itself.
final class SidecarStore: ResumeStoring {
    static func path(_ partPath: String) -> String { partPath + ".json" }

    static func read(_ url: URL) throws -> ResumeState { try MacDMJSON.decoder().decode(ResumeState.self, from: Data(contentsOf: url)) }

    private let lastPath = Mutex<String?>(nil)

    func load(_ id: Job.ID) throws -> ResumeState? { nil }

    func save(_ state: ResumeState) throws {
        let path = Self.path(state.partPath)
        let temporary = path + ".tmp"
        let descriptor = open(temporary, O_WRONLY | O_CREAT | O_TRUNC | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard descriptor >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        let file = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        try file.write(contentsOf: MacDMJSON.encoder().encode(state))
        try file.synchronize()
        try file.close()
        guard rename(temporary, path) == 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        lastPath.withLock { $0 = path }
    }

    func delete(_ id: Job.ID) { if let path = lastPath.withLock({ $0 }) { unlink(path) } }
}

private struct NoSecrets: SecretStoring {
    func get(_ key: SecretKey) throws -> String? { nil }
    func set(_ value: String?, for key: SecretKey) throws {}
    func removeAll(forJob id: Job.ID) throws {}
}

private struct NoProfiles: HostProfileStoring {
    func profile(forHost host: String) async -> HostProfile? { nil }
    func save(_ profile: HostProfile) async {}
    func reset() async {}
}
