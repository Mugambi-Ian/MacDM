import CryptoKit
import Foundation
import Network
import Synchronization

// Helpers for BitTorrent tests (spec/13 section 13). They have their own encoders and parsers, so
// that a mistake in MacDMTorrent cannot hide behind the same mistake here.

/// Runs `Tools/bttracker/tracker.py` for the life of this object. Options are listed at its top.
public final class TorrentTracker: Sendable {
    public struct Announce: Decodable, Sendable {
        /// `http` or `udp`.
        public var `protocol`: String
        public var infoHash: String
        public var peerID: String
        public var port: Int
        public var uploaded: Int64
        public var downloaded: Int64
        public var left: Int64
        public var event: String
        public var key: String
        public var query: String?

        private enum CodingKeys: String, CodingKey {
            case `protocol`, infoHash = "info_hash", peerID = "peer_id", port, uploaded, downloaded, left, event, key, query
        }
    }

    public struct Scrape: Decodable, Sendable {
        /// `http` or `udp`.
        public var scrape: String
        public var info_hashes: [String]
        public var path: String?
    }

    public struct Failure: Error {}

    public let httpURL: String
    public let udpURL: String
    private let process: Process
    private let input: Pipe
    private let folder: TemporaryDirectory

    public static func start(_ options: [String] = []) async throws -> TorrentTracker {
        let folder = try TemporaryDirectory()
        var root = URL(filePath: #filePath)
        for _ in 0..<5 { root.deleteLastPathComponent() }
        let process = Process()
        let (input, output) = (Pipe(), Pipe())
        process.executableURL = URL(filePath: "/usr/bin/env")
        process.arguments = ["python3", root.appending(path: "Tools/bttracker/tracker.py").path(percentEncoded: false),
                             "--log", folder.url.appending(path: "log.jsonl").path(percentEncoded: false), "--exit-with-stdin"] + options
        process.standardInput = input
        process.standardOutput = output
        try process.run()
        var line = Data()
        for try await byte in output.fileHandleForReading.bytes {
            if byte == UInt8(ascii: "\n") { break }
            line.append(byte)
        }
        guard let ports = try? JSONDecoder().decode([String: Int].self, from: line), let http = ports["http"], let udp = ports["udp"] else {
            process.terminate()
            throw Failure()
        }
        return TorrentTracker(host: options.contains("--ipv6") ? "[::1]" : "127.0.0.1", http: http, udp: udp, process: process, input: input, folder: folder)
    }

    private init(host: String, http: Int, udp: Int, process: Process, input: Pipe, folder: TemporaryDirectory) {
        httpURL = "http://\(host):\(http)/announce"
        udpURL = "udp://\(host):\(udp)"
        self.process = process
        self.input = input
        self.folder = folder
    }

    deinit { if process.isRunning { process.terminate() } }

    /// Every announce so far, oldest first.
    public func announces() -> [Announce] { entries() }
    public func scrapes() -> [Scrape] { entries() }

    private func entries<Entry: Decodable>() -> [Entry] {
        guard let text = try? String(contentsOf: folder.url.appending(path: "log.jsonl"), encoding: .utf8) else { return [] }
        // The last line may still be being written.
        return text.split(separator: "\n").compactMap { try? JSONDecoder().decode(Entry.self, from: Data($0.utf8)) }
    }
}

/// A torrent over generated content.
public struct TorrentFixture: Sendable {
    public struct File: Sendable {
        public var path: [String]
        public var content: RangeContent
        public var isPadding: Bool
        /// Padding with other bytes than zeros, which breaks the rules.
        public var isDirty: Bool
        public init(_ path: [String], size: Int64, seed: Int = 1, isPadding: Bool = false, isDirty: Bool = false) {
            self.isDirty = isDirty
            self.path = path
            content = RangeContent(seed: seed, size: size)
            self.isPadding = isPadding
        }
    }

    public let name: String
    public let files: [File]
    public let isSingleFile: Bool
    public let pieceLength: Int
    public let totalLength: Int64
    /// The bencoded `info` dictionary.
    public let info: Data
    public var metainfo: Data
    /// 20 bytes.
    public let infoHash: Data
    /// Version 2 and hybrid torrents: 32 bytes. `infoHash` of a pure version 2 torrent is the start of it.
    public private(set) var infoHashV2: Data?
    public var infoHashHex: String { infoHash.map { String(format: "%02x", $0) }.joined() }
    public var pieceCount: Int { Int((totalLength + Int64(pieceLength) - 1) / Int64(pieceLength)) }

    public static func single(_ name: String, size: Int64, seed: Int = 1, pieceLength: Int = 256 * 1024, trackers: [[String]] = [],
                              isPrivate: Bool = false) -> TorrentFixture {
        TorrentFixture(name: name, files: [File([name], size: size, seed: seed)], isSingleFile: true, pieceLength: pieceLength,
                       trackers: trackers, isPrivate: isPrivate)
    }

    public static func multiple(_ name: String, _ files: [File], pieceLength: Int = 256 * 1024, trackers: [[String]] = [],
                                isPrivate: Bool = false) -> TorrentFixture {
        TorrentFixture(name: name, files: files, isSingleFile: false, pieceLength: pieceLength, trackers: trackers, isPrivate: isPrivate)
    }

    private init(name: String, files: [File], isSingleFile: Bool, pieceLength: Int, trackers: [[String]], isPrivate: Bool) {
        self.name = name
        self.files = files
        self.isSingleFile = isSingleFile
        self.pieceLength = pieceLength
        let total = files.reduce(0) { $0 + $1.content.size }
        totalLength = total

        var pieces = Data()
        var offset: Int64 = 0
        while offset < total {
            let length = min(Int64(pieceLength), total - offset)
            pieces.append(contentsOf: Insecure.SHA1.hash(data: Self.data(files, offset, Int(length))))
            offset += length
        }

        func text(_ value: String) -> Data { Data("\(value.utf8.count):\(value)".utf8) }
        func number(_ value: Int64) -> Data { Data("i\(value)e".utf8) }
        func list(_ values: [Data]) -> Data { Data("l".utf8) + values.reduce(Data(), +) + Data("e".utf8) }
        // Keys are written in sorted order.
        var info = Data("d".utf8)
        if isSingleFile {
            info += text("length") + number(total)
        } else {
            info += text("files") + list(files.map { file in
                Data("d".utf8) + (file.isPadding ? text("attr") + text("p") : Data()) + text("length") + number(file.content.size)
                    + text("path") + list(file.path.map(text)) + Data("e".utf8)
            })
        }
        info += text("name") + text(name) + text("piece length") + number(Int64(pieceLength)) + Data("6:pieces\(pieces.count):".utf8) + pieces
        if isPrivate { info += text("private") + number(1) }
        info += Data("e".utf8)

        var metainfo = Data("d".utf8)
        if let first = trackers.first?.first { metainfo += text("announce") + text(first) }
        if !trackers.isEmpty { metainfo += text("announce-list") + list(trackers.map { list($0.map(text)) }) }
        metainfo += text("info") + info + Data("e".utf8)
        self.info = info
        self.metainfo = metainfo
        infoHash = Data(Insecure.SHA1.hash(data: info))
    }

    /// The torrent file with other fields around the same `info`: bencoded values by key. A version 2
    /// torrent keeps its piece layers, so the keys must come after that one, as `url-list` does.
    public func with(_ fields: [String: Data]) -> TorrentFixture {
        var copy = self
        guard infoHashV2 == nil else {
            copy.metainfo = fields.reduce(Data(metainfo.dropLast())) { $0 + Self.text($1.key) + $1.value } + Data("e".utf8)
            return copy
        }
        let entries = fields.merging(["info": info]) { first, _ in first }.sorted { $0.key.utf8.lexicographicallyPrecedes($1.key.utf8) }
        copy.metainfo = entries.reduce(Data("d".utf8)) { $0 + Self.text($1.key) + $1.value } + Data("e".utf8)
        return copy
    }

    /// `url-list` for `with`.
    public static func list(_ values: [String]) -> Data { Data("l".utf8) + values.reduce(Data()) { $0 + text($1) } + Data("e".utf8) }
    public static func text(_ value: String) -> Data { Data("\(value.utf8.count):\(value)".utf8) }

    /// For `TorrentsV2.swift`. `files` includes the padding.
    init(name: String, files: [File], isSingleFile: Bool, pieceLength: Int, info: Data, metainfo: Data, infoHash: Data, infoHashV2: Data) {
        self.name = name
        self.files = files
        self.isSingleFile = isSingleFile
        self.pieceLength = pieceLength
        totalLength = files.reduce(0) { $0 + $1.content.size }
        self.info = info
        self.metainfo = metainfo
        self.infoHash = infoHash
        self.infoHashV2 = infoHashV2
    }

    /// Bytes of the torrent's stream. Padding is zeros.
    public func data(offset: Int64, length: Int) -> Data { Self.data(files, offset, length) }

    static func data(_ files: [File], _ offset: Int64, _ length: Int) -> Data {
        var result = Data(capacity: length)
        var start: Int64 = 0
        let end = offset + Int64(length)
        for file in files {
            let from = max(offset, start)
            let to = min(end, start + file.content.size)
            if from < to {
                result.append(file.isPadding && !file.isDirty ? Data(count: Int(to - from)) : file.content.data((from - start)..<(to - start)))
            }
            start += file.content.size
        }
        return result
    }

    /// Writes the complete files into `folder`, as a finished download. Returns the file or folder.
    @discardableResult
    public func write(to folder: URL) throws -> URL {
        for file in files where !file.isPadding {
            let url = isSingleFile ? folder.appending(path: name) : file.path.reduce(folder.appending(path: name)) { $0.appending(path: $1) }
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            guard FileManager.default.createFile(atPath: url.path(percentEncoded: false), contents: nil) else { throw CocoaError(.fileWriteUnknown) }
            let handle = try FileHandle(forWritingTo: url)
            var position: Int64 = 0
            while position < file.content.size {
                let next = min(file.content.size, position + (1 << 20))
                try handle.write(contentsOf: file.content.data(position..<next))
                position = next
            }
            try handle.close()
        }
        return folder.appending(path: name)
    }

    /// SHA-256 of a file on disk, lowercase hex. nil when it cannot be read.
    public static func sha256(of url: URL) -> String? {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return nil }
        var hasher = SHA256()
        while let data = try? handle.read(upToCount: 1 << 20), !data.isEmpty { hasher.update(data: data) }
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }
}

/// One end of a raw TCP connection on loopback, for playing a peer by hand, badly if need be.
public final class ScriptedPeer: Sendable {
    public struct Closed: Error {}

    private let connection: NWConnection
    private static let queue = DispatchQueue(label: "local.macdm.tests.scripted-peer")

    init(_ connection: NWConnection) {
        self.connection = connection
        connection.start(queue: Self.queue)
    }

    public static func connect(toPort port: UInt16) -> ScriptedPeer {
        ScriptedPeer(NWConnection(host: "127.0.0.1", port: NWEndpoint.Port(rawValue: port)!, using: .tcp))
    }

    deinit { connection.cancel() }
    public func close() { connection.cancel() }

    /// Throws when the connection is gone.
    public func send(_ data: Data) async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, any Error>) in
            connection.send(content: data, completion: .contentProcessed { error in
                continuation.resume(with: error.map { .failure($0) } ?? .success(()))
            })
        }
    }

    /// Throws `Closed` at the end of the stream.
    public func receive(exactly count: Int) async throws -> Data {
        guard count > 0 else { return Data() }
        return try await withCheckedThrowingContinuation { continuation in
            connection.receive(minimumIncompleteLength: count, maximumLength: count) { data, _, _, _ in
                if let data, data.count == count { continuation.resume(returning: data) } else { continuation.resume(throwing: Closed()) }
            }
        }
    }

    /// Reads and discards what is there. False at the end of the stream.
    private func receiveAny() async -> Bool {
        await withCheckedContinuation { continuation in
            connection.receive(minimumIncompleteLength: 1, maximumLength: 1 << 16) { data, _, _, _ in continuation.resume(returning: data?.isEmpty == false) }
        }
    }

    /// Reads and discards until the other side closes. False if it has not after `limit` of real time.
    public func waitForClose(within limit: Duration) async -> Bool {
        let didTimeOut = Atomic(false)
        let timer = Task {
            guard (try? await Task.sleep(for: limit)) != nil else { return }
            didTimeOut.store(true, ordering: .relaxed)
            connection.cancel()
        }
        defer { timer.cancel() }
        while await receiveAny() {}
        return !didTimeOut.load(ordering: .relaxed)
    }

    // MARK: Protocol

    public static func handshake(infoHash: Data, peerID: String, reserved: [UInt8] = [0, 0, 0, 0, 0, 0x10, 0, 0]) -> Data {
        precondition(infoHash.count == 20 && peerID.utf8.count == 20)
        return Data([19]) + Data("BitTorrent protocol".utf8) + Data(reserved) + infoHash + Data(peerID.utf8)
    }

    public static func word(_ value: UInt32) -> Data { withUnsafeBytes(of: value.bigEndian) { Data($0) } }

    public static func frame(_ id: UInt8, _ payload: Data = Data()) -> Data { word(UInt32(payload.count + 1)) + Data([id]) + payload }

    /// The next message; nil for a keep-alive.
    public func receiveMessage() async throws -> (id: UInt8, payload: Data)? {
        let length = try await receive(exactly: 4).reduce(0) { $0 << 8 | Int($1) }
        guard length > 0 else { return nil }
        let body = try await receive(exactly: length)
        return (body[body.startIndex], Data(body.dropFirst()))
    }
}

/// A peer with every piece that answers all requests, truthfully or not. Listens on loopback.
public final class ScriptedSeeder: Sendable {
    public let port: UInt16
    private let listener: NWListener
    private let blocksServed: Counter
    /// Blocks sent so far, wrong ones included.
    public var served: Int { blocksServed.value.load(ordering: .relaxed) }

    private final class Counter: Sendable {
        let value = Atomic(0)
        let asked = Mutex<[Data]>([])
        let hashes = Mutex<[HashQuestion]>([])
    }

    /// A hash request (BEP 52, message 21).
    public struct HashQuestion: Sendable, Equatable {
        public var root: Data
        public var layer, index, length, proofLayers: Int
    }
    /// The info-hash of each handshake, and all hash requests.
    public var asked: [Data] { blocksServed.asked.withLock { $0 } }
    public var hashQuestions: [HashQuestion] { blocksServed.hashes.withLock { $0 } }

    /// `answer` makes the data for a block of the torrent's stream: (offset, length). nil: no answer.
    /// `knows`: closes connections for other info-hashes. `hashes`: answers hash requests; nil rejects.
    public static func start(_ fixture: TorrentFixture, peerID: String = "-XX0001-scriptedseed", knows: [Data]? = nil,
                             hashes: @escaping @Sendable (HashQuestion) -> Data? = { _ in nil },
                             answer: @escaping @Sendable (Int64, Int) -> Data?) async throws -> ScriptedSeeder {
        let parameters = NWParameters.tcp
        parameters.requiredInterfaceType = .loopback
        let listener = try NWListener(using: parameters)
        let served = Counter()
        listener.newConnectionHandler = { connection in
            let peer = ScriptedPeer(connection)
            Task { try? await serve(peer, fixture, peerID, served, knows, hashes, answer) }
        }
        let (states, continuation) = AsyncStream<NWListener.State>.makeStream()
        listener.stateUpdateHandler = { continuation.yield($0) }
        listener.start(queue: DispatchQueue(label: "local.macdm.tests.scripted-seeder"))
        for await state in states {
            if case .ready = state, let port = listener.port?.rawValue { return ScriptedSeeder(port: port, listener: listener, served: served) }
            if case .failed(let error) = state { throw error }
        }
        throw ScriptedPeer.Closed()
    }

    private init(port: UInt16, listener: NWListener, served: Counter) {
        self.port = port
        self.listener = listener
        blocksServed = served
    }

    deinit { listener.cancel() }

    private static func serve(_ peer: ScriptedPeer, _ fixture: TorrentFixture, _ peerID: String, _ served: Counter,
                              _ knows: [Data]?, _ hashes: @Sendable (HashQuestion) -> Data?, _ answer: @Sendable (Int64, Int) -> Data?) async throws {
        // Whichever of the torrent's hashes the other side asks for.
        let asked = Data(try await peer.receive(exactly: 68)[28..<48])
        served.asked.withLock { $0.append(asked) }
        guard knows?.contains(asked) ?? true else { return }
        var bits = Data(repeating: 0xFF, count: (fixture.pieceCount + 7) / 8)
        if fixture.pieceCount % 8 != 0 { bits[bits.count - 1] = UInt8(truncatingIfNeeded: 0xFF00 >> (fixture.pieceCount % 8)) }
        try await peer.send(ScriptedPeer.handshake(infoHash: asked, peerID: peerID, reserved: [UInt8](repeating: 0, count: 8))
            + ScriptedPeer.frame(5, bits) + ScriptedPeer.frame(1))
        while true {
            guard let message = try await peer.receiveMessage() else { continue }
            if message.id == 21, message.payload.count == 48 {
                let numbers = stride(from: 32, to: 48, by: 4).map { start in message.payload.dropFirst(start).prefix(4).reduce(0) { $0 << 8 | Int($1) } }
                let question = HashQuestion(root: Data(message.payload.prefix(32)), layer: numbers[0], index: numbers[1], length: numbers[2],
                                            proofLayers: numbers[3])
                served.hashes.withLock { $0.append(question) }
                let answer = hashes(question)
                try await peer.send(ScriptedPeer.frame(answer == nil ? 23 : 22, message.payload + (answer ?? Data())))
                continue
            }
            guard message.id == 6, message.payload.count == 12 else { continue }
            let words = stride(from: 0, to: 12, by: 4).map { start in message.payload.dropFirst(start).prefix(4).reduce(0) { $0 << 8 | Int64($1) } }
            guard let data = answer(words[0] * Int64(fixture.pieceLength) + words[1], Int(words[2])) else { continue }
            served.value.wrappingAdd(1, ordering: .relaxed)
            try await peer.send(ScriptedPeer.frame(7, message.payload.prefix(8) + data))
        }
    }
}
