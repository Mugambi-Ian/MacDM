import Foundation
import MacDMModels
import MacDMTestSupport
import Synchronization
import Testing
@testable import MacDMPost

final class FakeSystem: SystemActions {
    private let files = Mutex<[URL]>([])
    var finished: [URL] { files.withLock { $0 } }
    func open(_ file: URL) async {}
    func reveal(_ files: [URL]) async {}
    func moveToTrash(_ item: URL) async throws { throw CocoaError(.featureUnsupported) }
    func downloadFinished(_ file: URL) async { files.withLock { $0.append(file) } }
    func sleep() async throws {}
    func shutDown() async throws {}
    func quit() async {}
}

/// Answers from a script. With `holds` set, waits until `release()`.
actor FakePrompt: OwnerPrompting {
    private let choice: DuplicateChoice
    private let holds: Bool
    private var waiting: CheckedContinuation<Void, Never>?
    private(set) var asked: [URL] = []

    init(_ choice: DuplicateChoice = .keepBoth, holds: Bool = false) {
        self.choice = choice
        self.holds = holds
    }

    func duplicate(job: Job, existing: URL) async -> DuplicateChoice {
        asked.append(existing)
        if holds { await withCheckedContinuation { waiting = $0 } }
        return choice
    }

    func archivePassword(archiveName: String, previousWasWrong: Bool) async -> ArchivePasswordReply? { nil }

    func release() {
        waiting?.resume()
        waiting = nil
    }
}

struct NoTools: ToolLocating {
    func locate(_ tool: ExternalTool, preferredPath: String?) async -> ToolLocation? { nil }
}

/// Stands in for the Trash: a folder inside the test's own directory.
final class FakeTrash: Sendable {
    let folder: URL
    let fails: Bool

    init(folder: URL, fails: Bool = false) {
        self.folder = folder
        self.fails = fails
    }

    func take(_ file: URL) throws {
        if fails { throw CocoaError(.fileWriteNoPermission) }
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try FileManager.default.moveItem(
            at: file, to: folder.appending(path: FileName.deduplicated(file.lastPathComponent, in: folder)))
    }

    /// Name and contents of everything thrown away.
    var contents: [String: String] {
        let names = (try? FileManager.default.contentsOfDirectory(atPath: folder.path(percentEncoded: false))) ?? []
        return Dictionary(uniqueKeysWithValues: names.map {
            ($0, (try? String(contentsOf: folder.appending(path: $0), encoding: .utf8)) ?? "")
        })
    }
}

/// One test's world: a download folder, settings, stores, and fakes.
struct World {
    static let address = URL(string: "http://127.0.0.1:1/dl/file?token=abc")!
    static let finalAddress = URL(string: "http://user:secret@127.0.0.1:2/real/file?sig=xyz")!
    static let lastModified = "Tue, 15 Nov 1994 12:45:26 GMT"
    static let lastModifiedDate = Date(timeIntervalSince1970: 784_903_526)

    let temporary: TemporaryDirectory
    let downloads: URL
    var settings: Settings
    let resume = MemoryResumeStore()
    let system = FakeSystem()
    let trash: FakeTrash
    var prompt = FakePrompt()
    var others: [Job] = []

    init(trashFails: Bool = false) throws {
        temporary = try TemporaryDirectory()
        downloads = temporary.url.appending(path: "downloads", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: downloads, withIntermediateDirectories: true)
        trash = FakeTrash(folder: temporary.url.appending(path: "trash", directoryHint: .isDirectory), fails: trashFails)
        settings = Settings(paths: temporary.paths)
    }

    func processor(stages: [any PipelineStage] = PostPipeline.stages) -> PostProcessor {
        let settings = settings, others = others, trash = trash
        let environment = PostEnvironment(
            paths: temporary.paths, settings: { settings }, resumeStore: resume, secrets: MemorySecretStore(),
            allJobs: { others }, system: system, prompt: prompt, tools: NoTools(), clock: ManualClock())
        return PostProcessor(environment: environment, stages: stages) { try trash.take($0) }
    }

    func job(_ name: String, in directory: URL? = nil, origin: JobOrigin = .manual, setID: String? = nil,
             referer: URL? = nil) -> Job {
        Job(name: name, sources: [Source(url: Self.address)],
            destinationDirectory: (directory ?? downloads).path(percentEncoded: false),
            status: .processing, request: RequestContext(referer: referer), origin: origin, archiveSetID: setID)
    }

    /// Writes the part file and its sidecar, as the engine leaves them.
    func part(for job: Job, contents: String = "new", lastModified: String? = World.lastModified,
              finalURL: URL? = World.finalAddress) throws -> String {
        let file = URL(filePath: job.destinationDirectory)
            .appending(path: FileName.partFileName(for: job.name))
        try Data(contents.utf8).write(to: file)
        let path = file.path(percentEncoded: false)
        try resume.save(ResumeState(
            jobID: job.id, partPath: path, total: Int64(contents.utf8.count), lastModified: lastModified,
            segments: [], sources: [SourceResume(originalURL: Self.address, finalURL: finalURL)]))
        return path
    }

    func write(_ name: String, _ contents: String = "old", in directory: URL? = nil) throws {
        try Data(contents.utf8).write(to: (directory ?? downloads).appending(path: name))
    }

    func read(_ relative: String) -> String? {
        try? String(contentsOf: downloads.appending(path: relative), encoding: .utf8)
    }

    func listing(_ relative: String = "") -> Set<String> {
        let folder = downloads.appending(path: relative).path(percentEncoded: false)
        return Set((try? FileManager.default.contentsOfDirectory(atPath: folder)) ?? [])
    }

    func run(_ job: Job, partPath: String) async -> Outcome {
        await Outcome(processor().run(job, partPath: partPath))
    }
}

struct Outcome {
    var events: [PostEvent] = []

    init(_ stream: AsyncStream<PostEvent>) async {
        for await event in stream { events.append(event) }
    }

    var job: Job? { if case .done(let job) = events.last { job } else { nil } }
    var error: JobError? { if case .failed(let error, _) = events.last { error } else { nil } }
    var actualSHA256: String? { if case .failed(_, let hash) = events.last { hash } else { nil } }
    var stages: [PostStage] { events.compactMap { if case .stage(let stage) = $0 { stage } else { nil } } }
}
