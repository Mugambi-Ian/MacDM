import Foundation
import Network
import Synchronization

/// Runs `Tools/mse/mse.py`, the independent implementation of stream encryption.
public final class EncryptionReference: Sendable {
    public struct Failure: Error {}

    /// What the script saw of one handshake.
    public struct Handshake: Decodable, Sendable {
        public var ok: Bool
        public var error: String?
        public var provide: Int?
        public var select: Int?
        public var padding: Int?
        public var inner: Int?
        /// The initial payload, hex.
        public var payload: String?
    }

    private static var script: String {
        var root = URL(filePath: #filePath)
        for _ in 0..<5 { root.deleteLastPathComponent() }
        return root.appending(path: "Tools/mse/mse.py").path(percentEncoded: false)
    }

    /// Feeds lines to `vectors` or `power` and returns the lines that come out.
    public static func run(_ command: String, _ lines: [String]) async throws -> [String] {
        let folder = try TemporaryDirectory()
        let (input, output) = (folder.url.appending(path: "in"), folder.url.appending(path: "out"))
        try Data(lines.joined(separator: "\n").utf8).write(to: input)
        try Data().write(to: output)
        let process = Process()
        process.executableURL = URL(filePath: "/usr/bin/python3")
        process.arguments = [script, command]
        process.standardInput = try FileHandle(forReadingFrom: input)
        process.standardOutput = try FileHandle(forWritingTo: output)
        let status: Int32 = try await withCheckedThrowingContinuation { continuation in
            process.terminationHandler = { continuation.resume(returning: $0.terminationStatus) }
            do { try process.run() } catch {
                process.terminationHandler = nil
                continuation.resume(throwing: error)
            }
        }
        guard status == 0 else { throw Failure() }
        return try String(contentsOf: output, encoding: .utf8).split(separator: "\n").map(String.init)
    }

    /// Where the script listens.
    public let port: UInt16
    private let process: Process
    private let input: Pipe
    private let seen = Mutex<[Handshake]>([])
    public var handshakes: [Handshake] { seen.withLock { $0 } }

    /// `unwrap` takes encrypted connections and passes them on in plain to `forward`; `wrap` the
    /// other way round.
    public static func bridge(_ command: String, to forward: UInt16, torrent: Data, _ options: [String] = []) async throws -> EncryptionReference {
        let process = Process()
        let (input, output) = (Pipe(), Pipe())
        process.executableURL = URL(filePath: "/usr/bin/python3")
        process.arguments = [script, command, "--forward", String(forward), "--torrent", torrent.map { String(format: "%02x", $0) }.joined(),
                             "--exit-with-stdin"] + options
        process.standardInput = input
        process.standardOutput = output
        try process.run()
        // Not `FileHandle.bytes`: a read that waits there holds up every other one in the process.
        let (lines, continuation) = AsyncStream<String>.makeStream()
        let partial = Mutex(Data())
        output.fileHandleForReading.readabilityHandler = { handle in
            let data = handle.availableData
            guard !data.isEmpty else {
                handle.readabilityHandler = nil
                return continuation.finish()
            }
            partial.withLock { partial in
                partial += data
                while let end = partial.firstIndex(of: UInt8(ascii: "\n")) {
                    continuation.yield(String(decoding: partial[..<end], as: UTF8.self))
                    partial = Data(partial[partial.index(after: end)...])
                }
            }
        }
        var first: String?
        for await line in lines {
            first = line
            break
        }
        guard let first, let port = try JSONDecoder().decode([String: UInt16].self, from: Data(first.utf8))["port"] else {
            process.terminate()
            throw Failure()
        }
        let bridge = EncryptionReference(port: port, process: process, input: input)
        Task { [weak bridge] in
            for await line in lines {
                guard let handshake = try? JSONDecoder().decode(Handshake.self, from: Data(line.utf8)) else { continue }
                bridge?.seen.withLock { $0.append(handshake) }
            }
        }
        return bridge
    }

    private init(port: UInt16, process: Process, input: Pipe) {
        self.port = port
        self.process = process
        self.input = input
    }

    deinit { if process.isRunning { process.terminate() } }
}

/// Passes connections on to another port on this Mac and keeps a copy of every byte, as somebody
/// on the wire would see them.
public final class WireTap: Sendable {
    private static let queue = DispatchQueue(label: "local.macdm.tests.wire-tap")

    private final class Recording: Sendable { let connections = Mutex<[(up: Data, down: Data)]>([]) }

    public let port: UInt16
    private let listener: NWListener
    private let recording: Recording

    /// One entry per connection: what the caller sent and what came back.
    public var connections: [(up: Data, down: Data)] { recording.connections.withLock { $0 } }

    public static func start(to target: UInt16) async throws -> WireTap {
        let parameters = NWParameters.tcp
        parameters.requiredInterfaceType = .loopback
        let listener = try NWListener(using: parameters)
        let recording = Recording()
        listener.newConnectionHandler = { near in
            let far = NWConnection(host: "127.0.0.1", port: NWEndpoint.Port(rawValue: target)!, using: .tcp)
            let index = recording.connections.withLock { connections in
                connections.append((Data(), Data()))
                return connections.count - 1
            }
            for connection in [near, far] { connection.start(queue: queue) }
            pump(near, far) { data in recording.connections.withLock { $0[index].up += data } }
            pump(far, near) { data in recording.connections.withLock { $0[index].down += data } }
        }
        let (states, continuation) = AsyncStream<NWListener.State>.makeStream()
        listener.stateUpdateHandler = { continuation.yield($0) }
        listener.start(queue: queue)
        for await state in states {
            if case .ready = state, let port = listener.port?.rawValue { return WireTap(port: port, listener: listener, recording: recording) }
            if case .failed(let error) = state { throw error }
        }
        throw ScriptedPeer.Closed()
    }

    private init(port: UInt16, listener: NWListener, recording: Recording) {
        self.port = port
        self.listener = listener
        self.recording = recording
    }

    deinit { listener.cancel() }

    private static func pump(_ source: NWConnection, _ target: NWConnection, _ record: @escaping @Sendable (Data) -> Void) {
        source.receive(minimumIncompleteLength: 1, maximumLength: 65_536) { data, _, isComplete, error in
            if let data {
                record(data)
                target.send(content: data, completion: .contentProcessed { _ in })
            }
            guard !isComplete, error == nil else {
                target.send(content: nil, contentContext: .finalMessage, isComplete: true, completion: .contentProcessed { _ in target.cancel() })
                return
            }
            pump(source, target, record)
        }
    }
}
