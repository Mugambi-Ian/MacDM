import Foundation
import MacDMModels
import MacDMTestSupport
import Synchronization
import Testing
@testable import MacDMCapture

/// Stands in for the app. Records what the server hands over.
actor FakeHandler: CaptureHandling {
    private(set) var submitted: [JobDraft] = []
    private(set) var confirmed: [JobDraft] = []
    private(set) var paused: [Job.ID] = []
    private(set) var resumed: [Job.ID] = []
    var outcomes: [AddOutcome]?
    var jobs: [CaptureJob] = []
    var settings = Settings()
    let known = UUID()

    /// What `withdraw` says stays with MacDM.
    var keeps = false
    private(set) var withdrawn: [Job.ID] = []
    private var gate: CheckedContinuation<Void, Never>?
    private var holdsSubmissions = false
    var isHolding: Bool { gate != nil }

    func set(keeps: Bool) { self.keeps = keeps }
    /// The next `submit` waits until `release()`, like an app that is busy.
    func holdSubmission() { holdsSubmissions = true }
    func release() {
        gate?.resume()
        gate = nil
    }
    func withdraw(_ id: Job.ID) async -> Bool {
        withdrawn.append(id)
        return !keeps
    }

    func set(outcomes: [AddOutcome]) { self.outcomes = outcomes }
    func set(jobs: [CaptureJob]) { self.jobs = jobs }
    func set(settings: Settings) { self.settings = settings }

    func submit(_ drafts: [JobDraft]) async -> [AddOutcome] {
        submitted += drafts
        if holdsSubmissions {
            holdsSubmissions = false
            await withCheckedContinuation { gate = $0 }
        }
        return outcomes ?? drafts.map { _ in .added(UUID()) }
    }
    func confirm(_ drafts: [JobDraft]) async { confirmed += drafts }
    func captureStatus() async -> CaptureStatus { CaptureStatus(running: 3, queued: 5, bytesPerSecond: 8_300_000) }
    func activeJobs(limit: Int) async -> [CaptureJob] { jobs }
    func pauseJob(_ id: Job.ID) async -> Bool { paused.append(id); return id == known }
    func resumeJob(_ id: Job.ID) async -> Bool { resumed.append(id); return id == known }
    func captureSettings() async -> Settings { settings }
}

/// A server on a free port with its own data directory and a clock that stands still.
struct Harness {
    let directory: TemporaryDirectory
    let handler = FakeHandler()
    let clock = ManualClock()
    let server: CaptureServer
    let port: Int
    let token: String

    init(handler other: (any CaptureHandling)? = nil) async throws {
        directory = try TemporaryDirectory()
        server = CaptureServer(paths: directory.paths, handler: other ?? handler,
                               clock: clock)
        port = try await server.start(port: 0)
        token = try await server.token()
    }

    /// A well-formed request; pass nil to leave a header out.
    func request(_ method: String, _ target: String, token: String?? = nil, host: String? = nil,
                 origin: String? = nil, type: String? = "application/json", headers: [String] = [],
                 body: String? = nil) -> Data {
        var lines = ["\(method) \(target) HTTP/1.1", "Host: \(host ?? "127.0.0.1:\(port)")"]
        if let token = token ?? self.token { lines.append("Authorization: Bearer \(token)") }
        if let origin { lines.append("Origin: \(origin)") }
        if method == "POST" {
            if let type { lines.append("Content-Type: \(type)") }
            lines.append("Content-Length: \(body?.utf8.count ?? 0)")
        }
        return Data(((lines + headers).joined(separator: "\r\n") + "\r\n\r\n" + (body ?? "")).utf8)
    }

    func send(_ data: Data) async throws -> Reply? {
        let port = port
        return try await blocking { try RawSocket(port: port).exchange(data) }
    }

    func post(_ job: String, extra: String = "") async throws -> Reply? {
        try await send(request("POST", "/v1/jobs", body: "{\"jobs\":[\(job)]\(extra)}"))
    }
}

struct Reply: Sendable {
    var status: Int
    var headers: [String: String]
    var body: Data

    /// nil when the server closed without answering.
    init?(_ data: Data) {
        guard let end = data.firstRange(of: Data("\r\n\r\n".utf8)) else { return nil }
        var lines = String(decoding: data[..<end.lowerBound], as: UTF8.self).components(separatedBy: "\r\n")
        let parts = lines.removeFirst().split(separator: " ")
        guard parts.count >= 2, let status = Int(parts[1]) else { return nil }
        self.status = status
        headers = Dictionary(lines.map { line in
            let pair = line.split(separator: ":", maxSplits: 1)
            return (pair[0].lowercased(), pair[1].trimmingCharacters(in: .whitespaces))
        }, uniquingKeysWith: { $0 + ", " + $1 })
        body = Data(data[end.upperBound...])
    }

    var json: JSONValue? { try? JSONDecoder().decode(JSONValue.self, from: body) }
    var hasCORSHeaders: Bool { headers.keys.contains { $0.hasPrefix("access-control-") } }
}

/// A blocking TCP socket. Use it inside `blocking`.
/// Used by one thread at a time.
final class RawSocket: @unchecked Sendable {
    private let descriptor: Int32

    /// Throws `POSIXError` when the connection is refused or takes more than 3 seconds.
    init(address: String = "127.0.0.1", port: Int) throws {
        let isV6 = address.contains(":")
        descriptor = socket(isV6 ? AF_INET6 : AF_INET, SOCK_STREAM, 0)
        guard descriptor >= 0 else { throw Self.error() }
        var one: Int32 = 1
        setsockopt(descriptor, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout<Int32>.size))
        var limit = timeval(tv_sec: 120, tv_usec: 0)
        setsockopt(descriptor, SOL_SOCKET, SO_RCVTIMEO, &limit, socklen_t(MemoryLayout<timeval>.size))
        setsockopt(descriptor, SOL_SOCKET, SO_SNDTIMEO, &limit, socklen_t(MemoryLayout<timeval>.size))
        var seconds: Int32 = 3
        setsockopt(descriptor, IPPROTO_TCP, TCP_CONNECTIONTIMEOUT, &seconds, socklen_t(MemoryLayout<Int32>.size))

        var result: Int32
        if isV6 {
            var target = sockaddr_in6()
            target.sin6_family = sa_family_t(AF_INET6)
            target.sin6_port = in_port_t(port).bigEndian
            inet_pton(AF_INET6, address, &target.sin6_addr)
            result = withUnsafePointer(to: &target) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    connect(descriptor, $0, socklen_t(MemoryLayout<sockaddr_in6>.size))
                }
            }
        } else {
            var target = sockaddr_in()
            target.sin_family = sa_family_t(AF_INET)
            target.sin_port = in_port_t(port).bigEndian
            inet_pton(AF_INET, address, &target.sin_addr)
            result = withUnsafePointer(to: &target) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    connect(descriptor, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
                }
            }
        }
        // `deinit` closes the socket if this throws.
        guard result == 0 else { throw Self.error() }
    }

    deinit { close(descriptor) }

    /// False once the server has closed the connection.
    @discardableResult
    func write(_ data: Data) -> Bool {
        data.withUnsafeBytes { buffer in
            var offset = 0
            while offset < buffer.count {
                let count = Darwin.send(descriptor, buffer.baseAddress! + offset, buffer.count - offset, 0)
                guard count > 0 else { return false }
                offset += count
            }
            return true
        }
    }

    func finishWriting() { shutdown(descriptor, SHUT_WR) }

    /// Everything until the server closes. Throws if it has not within 2 minutes, which only a very busy Mac needs.
    func readToEnd() throws -> Data {
        var result = Data()
        var chunk = [UInt8](repeating: 0, count: 65536)
        while true {
            let count = recv(descriptor, &chunk, chunk.count, 0)
            if count > 0 { result.append(contentsOf: chunk[..<count]); continue }
            if count == 0 || errno == ECONNRESET { return result }
            throw Self.error()
        }
    }

    func exchange(_ data: Data) throws -> Reply? {
        write(data)
        return Reply(try readToEnd())
    }

    private static func error() -> POSIXError { POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
}

/// Runs blocking socket calls away from the tasks that serve them.
func blocking<T: Sendable>(_ work: @escaping @Sendable () throws -> T) async throws -> T {
    try await withCheckedThrowingContinuation { continuation in
        Thread.detachNewThread { continuation.resume(with: Result { try work() }) }
    }
}

/// Polls in real time, for effects that another task has yet to produce.
func eventually(_ condition: () async -> Bool) async -> Bool {
    for _ in 0..<12_000 {
        if await condition() { return true }
        try? await Task.sleep(for: .milliseconds(10))
    }
    return false
}

extension Tag { @Tag static var slow: Self }

/// Repeatable random numbers for the fuzz cases.
struct SeededGenerator: RandomNumberGenerator {
    var state: UInt64
    mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }
}
