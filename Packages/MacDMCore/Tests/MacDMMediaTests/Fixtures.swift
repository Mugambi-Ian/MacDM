import Foundation
@testable import MacDMMedia
import MacDMEngine
import MacDMModels
import MacDMStore
import MacDMTestSupport
import Synchronization
import Testing

/// ffmpeg and ffprobe on this Mac; nil when they are not installed.
enum Tools {
    static let ffmpeg = find("ffmpeg")
    static let ffprobe = find("ffprobe")
    static var areThere: Bool { ffmpeg != nil && ffprobe != nil }

    private static func find(_ name: String) -> String? {
        ["/opt/homebrew/bin/", "/usr/local/bin/"].map { $0 + name }.first { FileManager.default.isExecutableFile(atPath: $0) }
    }

    /// Output and status. Ends by itself; never `waitUntilExit` on a concurrency thread.
    @discardableResult
    static func run(_ path: String, _ arguments: [String], in directory: URL) async throws -> String {
        let lines = Mutex<[String]>([])
        let result = try await ToolProcess.run(path, arguments, in: directory) { line in lines.withLock { $0.append(line) } }
        guard result.status == 0 else { throw Failure(description: "\(arguments.last ?? path): \(result.errors.joined(separator: "\n"))") }
        return lines.withLock { $0.joined(separator: "\n") }
    }

    struct Failure: Error, CustomStringConvertible { var description: String }
}

extension Trait where Self == ConditionTrait {
    static var needsFFmpeg: Self { .enabled(if: Tools.areThere, "ffmpeg and ffprobe are not installed (brew install ffmpeg)") }
}

/// Everything that runs ffmpeg, one test at a time: many encoders at once would slow down the timing
/// tests of other modules. Each format adds a suite of its own.
@Suite(.needsFFmpeg, .serialized) enum FFmpegTests {}

/// `RangeServer`, ended without `Process.waitUntilExit()`, which may hang on a concurrency thread.
final class TestServer: Sendable {
    private let inner: RangeServer
    init() async throws { inner = try await RangeServer.start() }
    deinit {
        guard let process = Mirror(reflecting: inner).descendant("process") as? Process, process.isRunning else { return }
        process.terminate()
        for _ in 0..<2000 where process.isRunning { usleep(5000) }
    }

    var folder: URL { inner.staticDirectory }
    func url(_ path: String, _ options: [String: String] = [:]) -> URL { inner.staticURL(path, options) }
    func requests() throws -> [RangeServer.Request] { try inner.requests() }

    /// Requests for one file or for all files with an ending.
    func count(_ ending: String) throws -> Int { try requests().count { $0.path.hasSuffix(ending) } }

    func write(_ name: String, _ text: String) throws { try Data(text.utf8).write(to: folder.appending(path: name)) }
    func read(_ name: String) throws -> String { try String(contentsOf: folder.appending(path: name), encoding: .utf8) }

    /// Adds a query to every address line of a playlist that `isMatch` accepts.
    func addQuery(_ query: String, to playlist: String, savingAs name: String? = nil, where isMatch: (String) -> Bool = { _ in true }) throws {
        let lines = try read(playlist).split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
        try write(name ?? playlist, lines.map { !$0.hasPrefix("#") && !$0.isEmpty && isMatch($0) ? "\($0)?\(query)" : $0 }.joined(separator: "\n"))
    }
}

/// Synthetic streams, made in the server's folder.
struct Fixture {
    static let seconds = 6.0
    let server: TestServer

    func ffmpeg(_ arguments: [String]) async throws {
        try await Tools.run(try #require(Tools.ffmpeg), ["-hide_banner", "-nostdin", "-y", "-loglevel", "error"] + arguments, in: server.folder)
    }

    static let sound = ["-c:a", "aac", "-ar", "48000"]
    static func picture(_ height: Int) -> [String] {
        ["-vf", "scale=-2:\(height)", "-c:v", "libx264", "-preset", "ultrafast", "-g", "25", "-pix_fmt", "yuv420p"]
    }
    static func source(_ seconds: Double = seconds) -> [String] { ["-f", "lavfi", "-t", "\(seconds)", "-i", "testsrc2=size=640x360:rate=25"] }
    static func tone(_ frequency: Int, _ seconds: Double = seconds) -> [String] {
        ["-f", "lavfi", "-t", "\(seconds)", "-i", "sine=frequency=\(frequency):sample_rate=48000"]
    }
    private static let hls = ["-f", "hls", "-hls_time", "1", "-hls_playlist_type", "vod"]

    /// `<name>.m3u8` with `<name>N.ts`, sound included.
    func ts(_ name: String, height: Int = 180, extra: [String] = []) async throws {
        try await ffmpeg(Self.source() + Self.tone(440) + Self.picture(height) + Self.sound + Self.hls + extra + ["\(name).m3u8"])
    }

    func fmp4Video(_ name: String, height: Int = 180, extra: [String] = []) async throws {
        try await ffmpeg(Self.source() + Self.picture(height) + Self.hls
            + ["-hls_segment_type", "fmp4", "-hls_fmp4_init_filename", "\(name)-init.mp4"] + extra + ["\(name).m3u8"])
    }

    func fmp4Audio(_ name: String, frequency: Int) async throws {
        try await ffmpeg(Self.tone(frequency) + Self.sound + Self.hls + ["-hls_segment_type", "fmp4", "-hls_fmp4_init_filename", "\(name)-init.mp4", "\(name).m3u8"])
    }

    func encryptedTS(_ name: String) async throws {
        try await ts(name)
        try await encryptPieces(name)
    }

    /// Encrypts the initialisation segment of a playlist and names its key before it.
    func encryptBeginning(_ name: String) async throws {
        let bytes = (0..<16).map { UInt8(200 + $0) }
        try Data(bytes).write(to: server.folder.appending(path: "\(name)-i.key"))
        _ = try await Tools.run("/usr/bin/openssl", ["enc", "-aes-128-cbc", "-in", "\(name)-init.mp4", "-out", "enc-init.mp4",
                                                     "-K", bytes.map { String(format: "%02x", $0) }.joined(), "-iv", String(repeating: "5a", count: 16)], in: server.folder)
        let key = "#EXT-X-KEY:METHOD=AES-128,URI=\"\(name)-i.key\",IV=0x\(String(repeating: "5a", count: 16))"
        try server.write("\(name).m3u8", try server.read("\(name).m3u8").replacingOccurrences(of: "#EXT-X-MAP:URI=\"\(name)-init.mp4\"", with: "\(key)\n#EXT-X-MAP:URI=\"enc-init.mp4\""))
    }

    /// Encrypts the pieces of a playlist, with a change of key at each one.
    func encryptPieces(_ name: String) async throws {
        let plain = try server.read("\(name).m3u8").split(separator: "\n").map(String.init)
        var lines: [String] = []
        var index = 0
        for line in plain {
            if line.hasPrefix("#EXTINF") {
                // Two keys in turn; the IV is left to the sequence number for the first one.
                let key = "\(name)-\(index % 2).key"
                let bytes = (0..<16).map { UInt8($0 * 7 + index % 2) }
                try Data(bytes).write(to: server.folder.appending(path: key))
                lines.append("#EXT-X-KEY:METHOD=AES-128,URI=\"\(key)\"" + (index % 2 == 1 ? ",IV=0x\(String(repeating: "a5", count: 16))" : ""))
                lines.append(line)
            } else if !line.hasPrefix("#") {
                let key = (0..<16).map { String(format: "%02x", $0 * 7 + index % 2) }.joined()
                let iv = index % 2 == 1 ? String(repeating: "a5", count: 16) : String(format: "%032x", index)
                _ = try await Tools.run("/usr/bin/openssl", ["enc", "-aes-128-cbc", "-in", line, "-out", "enc-\(line)", "-K", key, "-iv", iv], in: server.folder)
                lines.append("enc-\(line)")
                index += 1
            } else {
                lines.append(line)
            }
        }
        try server.write("\(name).m3u8", lines.joined(separator: "\n"))
    }

    /// Three qualities, two languages, one subtitle track.
    func master() async throws {
        for height in [180, 270, 360] { try await fmp4Video("v\(height)", height: height) }
        try await fmp4Audio("en", frequency: 440)
        try await fmp4Audio("fr", frequency: 660)
        let cue = "00:00:01.000 --> 00:00:02.500\nfirst\n"
        try server.write("s0.vtt", "WEBVTT\nX-TIMESTAMP-MAP=LOCAL:00:00:00.000,MPEGTS:900000\n\n\(cue)")
        // The next piece repeats the cue, as real ones do.
        try server.write("s1.vtt", "WEBVTT\nX-TIMESTAMP-MAP=MPEGTS:1170000,LOCAL:00:00:03.000\n\n\(cue)\n00:00:04.000 --> 00:00:05.000\nsecond\n")
        try server.write("subs.m3u8", "#EXTM3U\n#EXT-X-TARGETDURATION:3\n#EXTINF:3,\ns0.vtt\n#EXTINF:3,\ns1.vtt\n#EXT-X-ENDLIST\n")
        try server.write("master.m3u8", """
            #EXTM3U
            #EXT-X-MEDIA:TYPE=AUDIO,GROUP-ID="a",NAME="Français",LANGUAGE="fr",AUTOSELECT=YES,URI="fr.m3u8",CHANNELS="1"
            #EXT-X-MEDIA:TYPE=AUDIO,GROUP-ID="a",NAME="English",LANGUAGE="en",DEFAULT=YES,AUTOSELECT=YES,URI="en.m3u8",CHANNELS="1"
            #EXT-X-MEDIA:TYPE=SUBTITLES,GROUP-ID="s",NAME="English",LANGUAGE="en",URI="subs.m3u8"
            #EXT-X-STREAM-INF:BANDWIDTH=300000,RESOLUTION=320x180,CODECS="avc1.42c01e,mp4a.40.2",AUDIO="a",SUBTITLES="s",FRAME-RATE=25.000
            v180.m3u8
            #EXT-X-STREAM-INF:BANDWIDTH=900000,RESOLUTION=640x360,CODECS="avc1.42c01e,mp4a.40.2",AUDIO="a",SUBTITLES="s",FRAME-RATE=25.000
            v360.m3u8
            #EXT-X-STREAM-INF:BANDWIDTH=600000,RESOLUTION=480x270,CODECS="avc1.42c01e,mp4a.40.2",AUDIO="a",SUBTITLES="s",FRAME-RATE=25.000
            v270.m3u8
            """)
    }

    /// Video with a sound codec that ffmpeg does not put into MP4.
    func trueHD(_ name: String) async throws {
        try await ffmpeg(Self.source(2) + Self.tone(440, 2) + Self.picture(180) + ["-c:a", "truehd", "-strict", "-2", "-f", "mpegts", "\(name)0.ts"])
        try server.write("\(name).m3u8", "#EXTM3U\n#EXT-X-TARGETDURATION:2\n#EXTINF:2,\n\(name)0.ts\n#EXT-X-ENDLIST\n")
    }
}

/// What ffprobe says about a file.
struct Probe: Decodable {
    struct Stream: Decodable {
        var codec_type: String
        var codec_name: String
        var height: Int?
        var tags: [String: String]?
    }
    struct Format: Decodable {
        var duration: String?
        var format_name: String
    }
    var streams: [Stream]
    var format: Format

    var duration: Double { format.duration.flatMap(Double.init) ?? 0 }
    var kinds: [String] { streams.map(\.codec_type) }

    init(_ path: String) async throws {
        let folder = URL(filePath: path).deletingLastPathComponent()
        let text = try await Tools.run(try #require(Tools.ffprobe), ["-v", "error", "-show_streams", "-show_format", "-of", "json", path], in: folder)
        self = try JSONDecoder().decode(Probe.self, from: Data(text.utf8))
        // Every packet decodes: missing or damaged pieces would show here.
        try await Tools.run(try #require(Tools.ffmpeg), ["-v", "error", "-nostdin", "-xerror", "-i", path, "-f", "null", "-"], in: folder)
    }
}

/// Real time, but every wait is `factor` times shorter.
struct FastClock: Clock {
    typealias Duration = Swift.Duration
    struct Instant: InstantProtocol {
        var offset: Swift.Duration
        func advanced(by duration: Swift.Duration) -> Instant { Instant(offset: offset + duration) }
        func duration(to other: Instant) -> Swift.Duration { other.offset - offset }
        static func < (a: Instant, b: Instant) -> Bool { a.offset < b.offset }
    }
    let factor: Int
    private let origin = ContinuousClock.now

    var now: Instant { Instant(offset: (ContinuousClock.now - origin) * factor) }
    var minimumResolution: Swift.Duration { .zero }
    func sleep(until deadline: Instant, tolerance: Swift.Duration?) async throws {
        try await ContinuousClock().sleep(for: max(.zero, deadline.offset - now.offset) / factor)
    }
}

struct FixedTool: ToolLocating {
    var path: String?
    func locate(_ tool: ExternalTool, preferredPath: String?) async -> ToolLocation? { path.map { ToolLocation(path: $0) } }
}

struct Outcome {
    var events: [JobEvent] = []
    var finished: FinishedDownload? { if case .finished(let file) = events.last { file } else { nil } }
    var paused: ResumeState? { if case .paused(let state) = events.last { state } else { nil } }
    var failure: EngineError? { if case .failed(let error, _) = events.last { error } else { nil } }
    var progress: [JobProgress] { events.compactMap { if case .progress(let value) = $0 { value } else { nil } } }
    var warnings: [EngineWarning] { events.compactMap { if case .warning(let value) = $0 { value } else { nil } } }
    var isMerging: Bool { events.contains { if case .merging = $0 { true } else { false } } }
}

/// The downloader with everything it needs, in a folder of its own. `relaunch` gives a new one over
/// the same folder, as after the app was quit.
final class Harness: Sendable {
    let directory: TemporaryDirectory
    let downloader: MediaDownloader
    let engine: DownloadEngine
    let settings: Settings
    let job: Job
    private let tools: any ToolLocating
    private let clock: any Clock<Duration>

    init(_ url: URL, name: String = "movie.mp4", settings: Settings = Settings(), tools: any ToolLocating = ToolLocator(),
         clock: any Clock<Duration> = ContinuousClock(), directory: TemporaryDirectory? = nil, id: UUID = UUID(), edit: (inout Job) -> Void = { _ in }) throws {
        self.directory = try directory ?? TemporaryDirectory()
        self.settings = settings
        self.tools = tools
        self.clock = clock
        let secrets = MemorySecretStore()
        let sessions = SessionFactory { configuration, delegate, queue in
            LoopbackGuard.install(in: configuration)
            return URLSession(configuration: configuration, delegate: delegate, delegateQueue: queue)
        }
        engine = DownloadEngine(environment: EngineEnvironment(resumeStore: MemoryResumeStore(), secrets: secrets, hostProfiles: MemoryHostProfileStore(),
                                                                settings: { EngineSettings(settings) }, clock: clock, sessionFactory: sessions))
        downloader = MediaDownloader(environment: MediaEnvironment(paths: self.directory.paths, engine: engine, secrets: secrets, settings: { settings },
                                                                    tools: tools, clock: clock))
        let output = self.directory.paths.defaultDownloadDirectory
        try FileManager.default.createDirectory(at: output, withIntermediateDirectories: true)
        var job = Job(id: id, kind: .hls, name: name, sources: [Source(url: url)], destinationDirectory: output.path(percentEncoded: false), status: .running)
        edit(&job)
        self.job = job
    }

    func relaunch(url: URL? = nil, settings: Settings? = nil, tools: (any ToolLocating)? = nil) throws -> Harness {
        try Harness(url ?? job.sources[0].url, name: job.name, settings: settings ?? self.settings, tools: tools ?? self.tools, clock: clock, directory: directory, id: job.id)
    }

    var work: URL { directory.paths.mediaDirectory(job.id) }
    var hasWork: Bool { FileManager.default.fileExists(atPath: work.path(percentEncoded: false)) }
    var outputs: [String] { (try? FileManager.default.contentsOfDirectory(atPath: job.destinationDirectory)) ?? [] }

    func inspect() async throws -> MediaManifest { try await downloader.inspect(job.sources[0].url, context: RequestContext(), secrets: JobSecrets()) }

    /// Runs to the end of the stream.
    func run(_ selection: MediaSelection = MediaSelection(), onEvent: (JobEvent) async -> Void = { _ in }) async -> Outcome {
        var outcome = Outcome()
        for await event in downloader.start(job, selection: selection, resume: nil) {
            outcome.events.append(event)
            await onEvent(event)
        }
        // The guard's own tests run in this process too and use that name.
        #expect(LoopbackGuard.violations.filter { $0 != "guard-test.invalid" } == [])
        return outcome
    }

    /// Pauses once `fraction` of the pieces are complete.
    func run(_ selection: MediaSelection = MediaSelection(), pausingAt fraction: Double) async -> Outcome {
        let isPausing = Mutex(false)
        return await run(selection) { event in
            guard case .progress(let progress) = event, progress.fraction ?? 0 >= fraction, !isPausing.withLock({ $0 }) else { return }
            isPausing.withLock { $0 = true }
            Task { await self.downloader.pause(self.job.id) }
        }
    }
}

func failure(of body: () async throws -> Void) async -> EngineError? {
    do { try await body(); return nil } catch { return error as? EngineError }
}

// MARK: Checks shared by the formats

func check(_ outcome: Outcome, _ harness: Harness, kinds: [String] = ["video", "audio"], seconds: Double = Fixture.seconds,
                   sourceLocation: SourceLocation = #_sourceLocation) async throws -> Probe {
    let file = try #require(outcome.finished, "\(outcome.events.suffix(2))", sourceLocation: sourceLocation)
    let probe = try await Probe(file.partPath)
    #expect(probe.kinds.sorted() == kinds.sorted(), sourceLocation: sourceLocation)
    #expect(abs(probe.duration - seconds) < 0.5, "\(probe.duration) s", sourceLocation: sourceLocation)
    #expect(file.bytes == WorkingDirectory.size(file.partPath), sourceLocation: sourceLocation)
    #expect(!harness.hasWork, sourceLocation: sourceLocation)
    #expect(outcome.isMerging, sourceLocation: sourceLocation)
    #expect(harness.outputs == [(file.partPath as NSString).lastPathComponent], sourceLocation: sourceLocation)
    return probe
}

/// Stands in for ffmpeg: says who it is and then hangs.
func hangingTool(_ directory: TemporaryDirectory) throws -> (tool: FixedTool, pid: URL) {
    let script = directory.url.appending(path: "slow-tool")
    let pid = directory.url.appending(path: "pid")
    try Data("#!/bin/sh\necho $$ > '\(pid.path(percentEncoded: false))'\nexec sleep 60\n".utf8).write(to: script)
    try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: script.path(percentEncoded: false))
    return (FixedTool(path: script.path(percentEncoded: false)), pid)
}

func runUntilMerging(_ harness: Harness, pid: URL, then action: @escaping @Sendable () async -> Void) async throws -> (Outcome, pid_t) {
    let outcome = await harness.run { event in
        guard case .merging = event else { return }
        Task {
            while (try? String(contentsOf: pid, encoding: .utf8))?.hasSuffix("\n") != true { try? await Task.sleep(for: .milliseconds(5)) }
            await action()
        }
    }
    let number = try #require(pid_t(try String(contentsOf: pid, encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines)))
    return (outcome, number)
}

/// The same numbers on every run.
struct Generator: RandomNumberGenerator {
    var state: UInt64
    mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }
}
