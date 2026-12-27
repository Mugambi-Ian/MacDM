import CryptoKit
import Foundation
import MacDMModels

/// Runs `Tools/rangeserver/rangeserver.py` for the life of this object (spec/12 section 5.1).
///
///     let server = try await RangeServer.start()
///     let url = server.url("file.bin", size: 1 << 20, seed: 7, ["throttle": "500000"])
///     #expect(downloadedHash == RangeContent(seed: 7, size: 1 << 20).sha256)
public final class RangeServer: Sendable {
    public let port: Int
    /// Files placed here are served under `/static/`.
    public let staticDirectory: URL

    private let process: Process
    /// The server exits when this closes, so it cannot outlive a crashed test process.
    private let input: Pipe
    private let workDirectory: TemporaryDirectory

    public struct Failure: Error, CustomStringConvertible {
        public var description: String
    }

    public static func start() async throws -> RangeServer {
        let work = try TemporaryDirectory()
        let staticDirectory = work.url.appending(path: "static", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: staticDirectory, withIntermediateDirectories: true)

        let process = Process()
        let input = Pipe()
        let output = Pipe()
        process.executableURL = URL(filePath: "/usr/bin/env")
        process.arguments = [
            "python3", script.path(percentEncoded: false),
            "--port", "0",
            "--static", staticDirectory.path(percentEncoded: false),
            "--log", work.url.appending(path: "requests.jsonl").path(percentEncoded: false),
            "--exit-with-stdin",
        ]
        process.standardInput = input
        process.standardOutput = output
        try process.run()

        var line = Data()
        for try await byte in output.fileHandleForReading.bytes {
            if byte == UInt8(ascii: "\n") { break }
            line.append(byte)
        }
        struct Hello: Decodable { var port: Int }
        guard let hello = try? JSONDecoder().decode(Hello.self, from: line) else {
            process.terminate()
            throw Failure(description: "rangeserver did not start")
        }
        return RangeServer(port: hello.port, staticDirectory: staticDirectory, process: process, input: input, workDirectory: work)
    }

    private init(port: Int, staticDirectory: URL, process: Process, input: Pipe, workDirectory: TemporaryDirectory) {
        self.port = port
        self.staticDirectory = staticDirectory
        self.process = process
        self.input = input
        self.workDirectory = workDirectory
    }

    deinit { stop() }

    /// Safe to call more than once, and always returns: the process is killed if it does not end by
    /// itself. `Process.waitUntilExit` is not used because it can miss the exit on a concurrency
    /// thread and wait for ever.
    public func stop() {
        guard process.isRunning else { return }
        process.terminate()
        process.waitByPolling(milliseconds: 3000)
        if process.isRunning {
            kill(process.processIdentifier, SIGKILL)
            process.waitByPolling(milliseconds: 3000)
        }
    }

    public var baseURL: URL { URL(string: "http://127.0.0.1:\(port)")! }

    /// `/f/<name>` with generated content. Options are listed at the top of `rangeserver.py`.
    public func url(_ name: String, size: Int64, seed: Int = 1, _ options: [String: String] = [:]) -> URL {
        let query = ["size": String(size), "seed": String(seed)].merging(options) { _, new in new }
        return baseURL.appending(path: "f/\(name)").appending(queryItems: query.sorted { $0.key < $1.key }.map(URLQueryItem.init))
    }

    public func staticURL(_ path: String, _ options: [String: String] = [:]) -> URL {
        let url = baseURL.appending(path: "static/\(path)")
        return options.isEmpty ? url : url.appending(queryItems: options.sorted { $0.key < $1.key }.map(URLQueryItem.init))
    }

    public struct Request: Decodable, Sendable {
        public var method: String
        public var path: String
        public var query: String
        /// The raw `Range` header.
        public var range: String?
        /// Names in lowercase.
        public var headers: [String: String]
        public var status: Int
        /// First and last byte about to be sent; nil when there is no body.
        public var first: Int64?
        public var last: Int64?
    }

    /// Every request answered so far, oldest first. Logged before the body is sent, so a request is
    /// always visible once the client has seen any of its response.
    public func requests() throws -> [Request] {
        let log = workDirectory.url.appending(path: "requests.jsonl")
        guard let text = try? String(contentsOf: log, encoding: .utf8) else { return [] }
        return try text.split(separator: "\n").map { try JSONDecoder().decode(Request.self, from: Data($0.utf8)) }
    }

    /// Found from this file's place in the repository.
    private static let script: URL = {
        var root = URL(filePath: #filePath)
        for _ in 0..<5 { root.deleteLastPathComponent() }
        return root.appending(path: "Tools/rangeserver/rangeserver.py")
    }()
}

extension Process {
    /// Use instead of `waitUntilExit()` in tests. Gives up after a minute; the caller's checks then fail
    /// instead of hanging.
    /// Blocks its thread, and there are only as many as the Mac has cores: for slow tools use `exited`.
    public func waitByPolling(milliseconds: Int = 60_000) {
        for _ in 0..<(milliseconds / 5) where isRunning { usleep(5000) }
    }

    /// Waits without holding a thread. False when the process still runs after five minutes, which only
    /// a very busy Mac needs; its `terminationStatus` must not be asked for then.
    public func exited() async throws -> Bool {
        let limit = ContinuousClock.now + .seconds(300)
        while isRunning, ContinuousClock.now < limit { try await Task.sleep(for: .milliseconds(20)) }
        return !isRunning
    }
}

/// The server's generated content, computed independently so that tests do not trust the server's
/// own idea of it. The scheme is described in `rangeserver.py`.
public struct RangeContent: Sendable {
    public let size: Int64
    private let seed: String
    private let pool: Data

    private static let block = 65_536
    private static let poolSpan = 262_144

    public init(seed: Int, size: Int64) {
        self.size = size
        self.seed = String(seed)
        var pool = Data(capacity: Self.poolSpan + Self.block)
        var counter = 0
        while pool.count < Self.poolSpan + Self.block {
            pool.append(contentsOf: SHA256.hash(data: Data("pool:\(seed):\(counter)".utf8)))
            counter += 1
        }
        self.pool = pool
    }

    public func data(_ range: Range<Int64>) -> Data {
        let range = range.clamped(to: 0..<size)
        var result = Data(capacity: Int(range.count))
        var position = range.lowerBound
        while position < range.upperBound {
            let index = position / Int64(Self.block)
            let offset = Int(position % Int64(Self.block))
            let count = Int(min(Int64(Self.block - offset), range.upperBound - position))
            result.append(blockData(index)[offset..<(offset + count)])
            position += Int64(count)
        }
        return result
    }

    /// Lowercase hex.
    public var sha256: String {
        var hasher = SHA256()
        var position: Int64 = 0
        while position < size {
            let end = min(size, position + Int64(Self.block))
            hasher.update(data: data(position..<end))
            position = end
        }
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }

    private func blockData(_ index: Int64) -> Data {
        let digest = Data(SHA256.hash(data: Data("block:\(seed):\(index)".utf8)))
        let start = digest.prefix(4).reduce(0) { $0 << 8 | Int($1) } % Self.poolSpan
        return digest + pool[start..<(start + Self.block - digest.count)]
    }
}
