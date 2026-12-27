import Foundation
import MacDMModels
import MacDMStore
import MacDMTestSupport
import Synchronization
import Testing
import zlib
@testable import MacDMPost

let sevenZipPath = "/opt/homebrew/bin/7zz"
let hasSevenZip = FileManager.default.isExecutableFile(atPath: sevenZipPath)

/// Only the built-in tools, plus whatever a test adds.
struct FixedTools: ToolLocating {
    var paths: [ExternalTool: String] = [.bsdtar: "/usr/bin/bsdtar", .ditto: "/usr/bin/ditto"]

    static var withSevenZip: FixedTools {
        var tools = FixedTools()
        tools.paths[.sevenZip] = sevenZipPath
        return tools
    }

    func locate(_ tool: ExternalTool, preferredPath: String?) async -> ToolLocation? {
        paths[tool].map { ToolLocation(path: $0) }
    }
}

/// Answers password questions from a list, then cancels.
actor PasswordPrompt: OwnerPrompting {
    private var replies: [ArchivePasswordReply]
    private(set) var asked: [Bool] = []

    init(_ replies: [String] = [], remember: Bool = false) {
        self.replies = replies.map { ArchivePasswordReply(password: $0, remember: remember) }
    }

    func duplicate(job: Job, existing: URL) async -> DuplicateChoice { .keepBoth }

    func archivePassword(archiveName: String, previousWasWrong: Bool) async -> ArchivePasswordReply? {
        asked.append(previousWasWrong)
        return replies.isEmpty ? nil : replies.removeFirst()
    }
}

/// The list the post-processor reads, changed by the test as downloads finish.
final class JobBox: Sendable {
    private let jobs = Mutex<[Job]>([])
    var all: [Job] { jobs.withLock { $0 } }
    func put(_ job: Job) {
        jobs.withLock { jobs in
            jobs.removeAll { $0.id == job.id }
            jobs.append(job)
        }
    }
}

/// A download folder, a source folder to build archives in, and a processor on real tools.
struct ArchiveWorld {
    let temporary: TemporaryDirectory
    let downloads: URL
    let work: URL
    let trash: FakeTrash
    let secrets = MemorySecretStore()
    let jobs = JobBox()
    var settings: Settings
    var tools = FixedTools.withSevenZip
    var prompt = PasswordPrompt()
    var clock: any Clock<Duration> = ContinuousClock()
    var now: @Sendable () -> Date = { .now }
    var space: Int64?

    init() throws {
        temporary = try TemporaryDirectory()
        downloads = temporary.url.appending(path: "downloads", directoryHint: .isDirectory)
        work = temporary.url.appending(path: "work", directoryHint: .isDirectory)
        for folder in [downloads, work] {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        }
        trash = FakeTrash(folder: temporary.url.appending(path: "trash", directoryHint: .isDirectory))
        settings = Settings(paths: temporary.paths)
        settings.autoExtract = true
    }

    func processor(rarWatch: ProcessRunner.Watch = .init()) -> PostProcessor {
        let settings = settings, jobs = jobs, trash = trash, space = space
        var environment = PostEnvironment(
            paths: temporary.paths, settings: { settings }, resumeStore: MemoryResumeStore(), secrets: secrets,
            allJobs: { jobs.all }, system: FakeSystem(), prompt: prompt, tools: tools, clock: clock)
        environment.now = now
        return PostProcessor(
            environment: environment, stages: [ExtractStage()],
            availableSpace: { space ?? ArchiveExtraction.volumeSpace($0) }, rarWatch: rarWatch
        ) { try trash.take($0) }
    }

    /// A job whose file is already at its final place; only the extract stage runs on it.
    func job(_ name: String, status: JobStatus = .processing, age: TimeInterval = 60) -> Job {
        let directory = downloads.path(percentEncoded: false)
        var job = Job(name: name, sources: [Source(url: World.address)], destinationDirectory: directory,
                      status: status, createdAt: Date.now.addingTimeInterval(-age))
        job.finalPath = downloads.appending(path: name).path(percentEncoded: false)
        return job
    }

    /// Jobs for all the names, sharing a set id, none finished yet.
    func set(_ names: [String]) -> [Job] {
        names.map { name in
            var job = job(name, status: .running)
            job.archiveSetID = ArchiveSet.setID(
                fileName: name, directory: job.destinationDirectory, siblings: names)
            jobs.put(job)
            return job
        }
    }

    /// The download of `job` finishes: its file appears and it goes through post-processing.
    @discardableResult
    func finish(_ job: Job, from file: URL? = nil, on processor: PostProcessor) async throws -> Outcome {
        var job = job
        job.status = .processing
        jobs.put(job)
        if let file {
            try FileManager.default.copyItem(at: file, to: downloads.appending(path: job.name))
        }
        let outcome = await Outcome(processor.run(job, partPath: ""))
        var done = outcome.job ?? job
        done.status = .completed
        jobs.put(done)
        return outcome
    }

    func data(_ count: Int, seed: UInt8 = 7) -> Data {
        var state = UInt64(seed) &* 0x9e37_79b9_7f4a_7c15 | 1
        return Data((0..<count).map { _ in
            state ^= state << 13
            state ^= state >> 7
            state ^= state << 17
            return UInt8(truncatingIfNeeded: state)
        })
    }

    @discardableResult
    func write(_ relative: String, _ contents: Data) throws -> URL {
        let file = work.appending(path: relative)
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try contents.write(to: file)
        return file
    }

    /// Runs a tool in the source folder.
    func tool(_ executable: String, _ arguments: [String]) async throws {
        let result = try await ProcessRunner.run(ProcessRunner.Request(
            executable: executable, arguments: arguments, environment: ["LANG": "en_US.UTF-8"],
            directory: work.path(percentEncoded: false)))
        try #require(result.status == 0, "\(executable): \(result.text)")
    }

    func sevenZip(_ arguments: [String]) async throws { try await tool(sevenZipPath, arguments) }

    /// Python's zip writer makes the entries no archiver would: any name, and links to anywhere.
    func hostileZip(_ name: String, files: [String] = [], links: [(String, String)] = []) async throws -> URL {
        let script = """
        import sys, zipfile, stat
        z = zipfile.ZipFile(sys.argv[1], 'w')
        args = iter(sys.argv[2:])
        for kind in args:
            path = next(args)
            if kind == 'f':
                z.writestr(path, 'payload')
            else:
                info = zipfile.ZipInfo(path)
                info.create_system = 3
                info.external_attr = (stat.S_IFLNK | 0o777) << 16
                z.writestr(info, next(args))
        """
        let archive = work.appending(path: name)
        try await tool("/usr/bin/python3", ["-I", "-c", script, archive.path(percentEncoded: false)]
            + files.flatMap { ["f", $0] } + links.flatMap { ["l", $0.0, $0.1] })
        return archive
    }

    func place(_ file: URL, as name: String? = nil) throws -> Job {
        let name = name ?? file.lastPathComponent
        try FileManager.default.copyItem(at: file, to: downloads.appending(path: name))
        return job(name)
    }

    func listing(_ relative: String = "") -> Set<String> {
        let folder = downloads.appending(path: relative).path(percentEncoded: false)
        return Set((try? FileManager.default.contentsOfDirectory(atPath: folder)) ?? [])
    }

    func read(_ relative: String) -> Data? { try? Data(contentsOf: downloads.appending(path: relative)) }

    /// Everything in the test's folder, to show that nothing was written where it should not be.
    func everything() -> Set<String> {
        Set((try? FileManager.default.subpathsOfDirectory(atPath: temporary.url.path(percentEncoded: false))) ?? [])
    }
}

extension Outcome {
    static func code(_ event: PostEvent?) -> String? {
        if case .failed(let error, _)? = event { error.code } else { nil }
    }

    var warnings: [String] { events.compactMap { if case .warning(let text) = $0 { text } else { nil } } }
}

/// RAR5 with stored data, written by hand: 7-Zip reads RAR but cannot write it.
enum Rar5 {
    private static func number(_ value: Int) -> [UInt8] {
        var value = value
        var bytes: [UInt8] = []
        repeat {
            let byte = UInt8(value & 0x7f)
            value >>= 7
            bytes.append(value > 0 ? byte | 0x80 : byte)
        } while value > 0
        return bytes
    }

    private static func crc(_ data: some Collection<UInt8>) -> [UInt8] {
        let bytes = Array(data)
        let value = bytes.withUnsafeBufferPointer { UInt32(zlib.crc32(0, $0.baseAddress, uInt($0.count))) }
        return (0..<4).map { UInt8(truncatingIfNeeded: value >> (8 * $0)) }
    }

    private static func header(_ body: [UInt8]) -> [UInt8] {
        let sized = number(body.count) + body
        return crc(sized) + sized
    }

    /// One volume per returned element, together holding one file. `link` makes the entry a
    /// symbolic link to that target.
    static func volumes(_ name: String, _ contents: Data, count: Int, link: String? = nil) -> [Data] {
        let whole = Array(contents)
        let size = (whole.count + count - 1) / count
        return (0..<count).map { index in
            let chunk = Array(whole[min(index * size, whole.count)..<min((index + 1) * size, whole.count)])
            let isLast = index == count - 1
            var out: [UInt8] = Array("Rar!".utf8) + [0x1a, 0x07, 0x01, 0x00]
            let archiveFlags = count > 1 ? (index > 0 ? 3 : 1) : 0
            out += header(number(1) + number(0) + number(archiveFlags) + (index > 0 ? number(index) : []))
            var flags = 2 | (index > 0 ? 8 : 0) | (isLast ? 0 : 16)
            var extra: [UInt8] = []
            if let link {
                let record = number(5) + number(1) + number(0) + number(link.utf8.count) + Array(link.utf8)
                extra = number(record.count) + record
                flags |= 1
            }
            var body = number(2) + number(flags) + (extra.isEmpty ? [] : number(extra.count))
            body += number(chunk.count) + number(4) + number(whole.count) + number(link == nil ? 0o100644 : 0o120777)
            body += crc(isLast ? whole : chunk) + number(0) + number(1) + number(name.utf8.count) + Array(name.utf8) + extra
            out += header(body) + chunk
            out += header(number(5) + number(0) + number(isLast ? 0 : 1))
            return Data(out)
        }
    }
}
