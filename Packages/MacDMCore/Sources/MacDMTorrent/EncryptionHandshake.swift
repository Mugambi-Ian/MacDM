import CommonCrypto
import CryptoKit
import Foundation
import Synchronization

// Message Stream Encryption, also called Protocol Encryption (spec/13 section 15). It hides torrent
// traffic from simple filtering. It is not confidentiality, and it does not prove who the peer is.

/// An RC4 key stream.
final class RC4: Sendable {
    /// `CCCryptorRef`.
    private let cryptor: Mutex<OpaquePointer>

    /// nil only when the system refuses the key or has no memory.
    init?(key: Data, discarding skipped: Int) {
        var reference: CCCryptorRef?
        let status = key.withUnsafeBytes {
            CCCryptorCreate(CCOperation(kCCEncrypt), CCAlgorithm(kCCAlgorithmRC4), 0, $0.baseAddress, $0.count, nil, &reference)
        }
        guard status == kCCSuccess, let reference else { return nil }
        cryptor = Mutex(reference)
        _ = apply(Data(count: skipped))
    }

    deinit { cryptor.withLock { _ = CCCryptorRelease($0) } }

    /// Encrypts or decrypts, which is the same, the next bytes of the stream.
    func apply(_ data: Data) -> Data {
        guard !data.isEmpty else { return data }
        var output = Data(count: data.count)
        let status = cryptor.withLock { cryptor in
            var written = 0
            return output.withUnsafeMutableBytes { output in
                data.withUnsafeBytes { CCCryptorUpdate(cryptor, $0.baseAddress, $0.count, output.baseAddress, output.count, &written) }
            }
        }
        // A stream cipher with a valid context and an output as long as the input cannot fail.
        precondition(status == kCCSuccess)
        return output
    }
}

/// One side of the handshake, without any network: bytes in, bytes out.
///
///     A to B: key, 0 to 512 random bytes
///     B to A: key, 0 to 512 random bytes
///     A to B: HASH(req1, S), HASH(req2, torrent) xor HASH(req3, S),
///             ENCRYPT(8 zeros, crypto_provide, length of pad C, pad C, length of IA), ENCRYPT(IA)
///     B to A: ENCRYPT(8 zeros, crypto_select, length of pad D, pad D)
///
/// S is the shared secret. Everything after is encrypted or not, as `crypto_select` says.
struct EncryptionHandshake: Sendable {
    struct Failure: Error, Equatable {
        enum Reason: Sendable { case badKey, notSynchronised, unknownTorrent, badVerification, noCommonMethod, oversizedPadding, unavailable }
        let reason: Reason
    }

    /// The values of `crypto_provide` and `crypto_select`.
    struct Methods: OptionSet, Sendable {
        let rawValue: UInt32
        static let plaintext = Methods(rawValue: 1)
        static let rc4 = Methods(rawValue: 2)
    }

    /// What is chosen by chance. Fixed only in tests.
    struct Randomness: Sendable {
        /// 160 bits.
        var exponent: [UInt8]
        /// After the key, and inside the encrypted part.
        var padding: Data
        var innerPadding: Data

        /// nil when the system has no random numbers to give.
        init?() {
            func bytes(_ count: Int) -> [UInt8]? {
                var bytes = [UInt8](repeating: 0, count: count)
                return SecRandomCopyBytes(kSecRandomDefault, count, &bytes) == errSecSuccess ? bytes : nil
            }
            guard let exponent = bytes(20), let first = bytes(Int.random(in: 0...maximumPadding)), let second = bytes(Int.random(in: 0...maximumPadding))
            else { return nil }
            self.init(exponent: exponent, padding: Data(first), innerPadding: Data(second))
        }

        init(exponent: [UInt8], padding: Data, innerPadding: Data) {
            self.exponent = exponent
            self.padding = padding
            self.innerPadding = innerPadding
        }
    }

    struct Result: Sendable {
        var method: Methods
        /// The torrent the initiator named.
        var infoHash: Digest20
        var outgoing: RC4
        var incoming: RC4
        /// How many of the bytes that follow are encrypted whatever the method: the initiator's
        /// first payload.
        var initialPayload: Int
        /// Already received, still as it came.
        var rest: Data
    }

    private enum Step {
        case key, synchronise
        /// Receiver only.
        case torrent, provide, provideEnd(padding: Int, Methods)
        /// Initiator only.
        case select, selectEnd(padding: Int, Methods)
        case done
    }

    static let maximumPadding = 512
    private static let verification = Data(count: 8)
    static let field = MontgomeryField(modulus: UInt768(bigEndian: [
        0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xC9, 0x0F, 0xDA, 0xA2, 0x21, 0x68, 0xC2, 0x34,
        0xC4, 0xC6, 0x62, 0x8B, 0x80, 0xDC, 0x1C, 0xD1, 0x29, 0x02, 0x4E, 0x08, 0x8A, 0x67, 0xCC, 0x74,
        0x02, 0x0B, 0xBE, 0xA6, 0x3B, 0x13, 0x9B, 0x22, 0x51, 0x4A, 0x08, 0x79, 0x8E, 0x34, 0x04, 0xDD,
        0xEF, 0x95, 0x19, 0xB3, 0xCD, 0x3A, 0x43, 0x1B, 0x30, 0x2B, 0x0A, 0x6D, 0xF2, 0x5F, 0x14, 0x37,
        0x4F, 0xE1, 0x35, 0x6D, 0x6D, 0x51, 0xC2, 0x45, 0xE4, 0x85, 0xB5, 0x76, 0x62, 0x5E, 0x7E, 0xC6,
        0xF4, 0x4C, 0x42, 0xE9, 0xA6, 0x3A, 0x36, 0x21, 0x00, 0x00, 0x00, 0x00, 0x00, 0x09, 0x05, 0x63,
    ])!)!

    private let isInitiator: Bool
    private let allowsPlaintext: Bool
    private let randomness: Randomness
    /// Initiator: the torrent and the first payload, which saves a round trip.
    private let torrent: Digest20?
    private let greeting: Data
    /// Receiver: every torrent a peer may ask for.
    private let candidates: @Sendable () -> [Digest20]

    private var step = Step.key
    /// Received and not used yet. Never more than one read beyond what a step waits for.
    private var buffer = Data()
    private var secret = Data()
    private var outgoing: RC4?
    private var incoming: RC4?
    /// Set when the handshake is over.
    private(set) var result: Result?

    init(connectingTo torrent: Digest20, greeting: Data, allowsPlaintext: Bool, randomness: Randomness) {
        // Longer than its length field can say: sent after the handshake would do, but nobody needs it.
        precondition(greeting.count <= Int(UInt16.max))
        isInitiator = true
        self.torrent = torrent
        self.greeting = greeting
        self.allowsPlaintext = allowsPlaintext
        self.randomness = randomness
        candidates = { [] }
    }

    init(acceptingFor candidates: @escaping @Sendable () -> [Digest20], allowsPlaintext: Bool, randomness: Randomness) {
        isInitiator = false
        torrent = nil
        greeting = Data()
        self.candidates = candidates
        self.allowsPlaintext = allowsPlaintext
        self.randomness = randomness
    }

    /// What to send before anything is received. Empty for the receiver.
    func opening() -> Data { isInitiator ? publicKey + randomness.padding : Data() }

    private var publicKey: Data { Data(Self.field.power(UInt768(2), randomness.exponent).bigEndian) }

    /// Takes any number of bytes and returns what to send now. After a failure the connection is of no use.
    mutating func receive(_ data: Data) throws(Failure) -> Data {
        buffer.append(data)
        var output = Data()
        while result == nil, let reply = try advance() { output += reply }
        return output
    }

    /// nil: more bytes are needed.
    private mutating func advance() throws(Failure) -> Data? {
        switch step {
        case .key:
            // A peer that greets without encryption, before it has understood a word.
            if isInitiator, buffer.count >= PeerHandshake.prefixLength, PeerHandshake.isPrefix(buffer) { throw Failure(reason: .notSynchronised) }
            guard let bytes = take(UInt768.byteCount) else { return nil }
            try agree(on: bytes)
            step = .synchronise
            return isInitiator ? try request() : publicKey + randomness.padding

        case .synchronise:
            // The receiver looks for a hash, the initiator for eight encrypted zeros: both know what
            // must come, but not how much padding comes first.
            let mark: Data
            if isInitiator {
                guard let incoming else { throw Failure(reason: .unavailable) }
                mark = pendingMark ?? incoming.apply(Self.verification)
                pendingMark = mark
            } else {
                mark = Self.hash("req1", secret)
            }
            guard let range = buffer.firstRange(of: mark) else {
                guard buffer.count < Self.maximumPadding + mark.count else { throw Failure(reason: .notSynchronised) }
                return nil
            }
            guard range.lowerBound - buffer.startIndex <= Self.maximumPadding else { throw Failure(reason: .notSynchronised) }
            buffer = Data(buffer[range.upperBound...])
            step = isInitiator ? .select : .torrent
            return Data()

        case .torrent:
            guard let bytes = take(20) else { return nil }
            let mask = Self.hash("req3", secret)
            let wanted = Data(zip(bytes, mask).map { $0 ^ $1 })
            guard let torrent = candidates().first(where: { Self.hash("req2", $0.bytes) == wanted }) else { throw Failure(reason: .unknownTorrent) }
            try makeKeys(torrent)
            named = torrent
            step = .provide
            return Data()

        case .provide:
            guard let bytes = try takeEncrypted(14) else { return nil }
            guard bytes.prefix(8) == Self.verification else { throw Failure(reason: .badVerification) }
            let offered = Methods(rawValue: Self.integer(bytes[8..<12]))
            let method: Methods
            if offered.contains(.rc4) { method = .rc4 }
            else if allowsPlaintext, offered.contains(.plaintext) { method = .plaintext }
            else { throw Failure(reason: .noCommonMethod) }
            step = .provideEnd(padding: try Self.padding(bytes[12..<14]), method)
            return Data()

        case .provideEnd(let padding, let method):
            guard let bytes = try takeEncrypted(padding + 2) else { return nil }
            guard let outgoing else { throw Failure(reason: .unavailable) }
            let reply = outgoing.apply(Self.verification + Self.bytes(method.rawValue) + Self.bytes(UInt16(randomness.innerPadding.count))
                + randomness.innerPadding)
            finish(method, initialPayload: Int(Self.integer(bytes.suffix(2))))
            return reply

        case .select:
            guard let bytes = try takeEncrypted(6) else { return nil }
            let method = Methods(rawValue: Self.integer(bytes[0..<4]))
            guard method == .rc4 || method == .plaintext && allowsPlaintext else { throw Failure(reason: .noCommonMethod) }
            step = .selectEnd(padding: try Self.padding(bytes[4..<6]), method)
            return Data()

        case .selectEnd(let padding, let method):
            guard try takeEncrypted(padding) != nil else { return nil }
            finish(method, initialPayload: 0)
            return Data()

        case .done:
            return nil
        }
    }

    private var pendingMark: Data?
    private var named: Digest20?

    private mutating func agree(on key: Data) throws(Failure) {
        // 0, 1 and p - 1 would make the secret a value that anyone can guess.
        var largest = Self.field.modulus.bigEndian
        largest[largest.count - 1] -= 1
        guard let other = UInt768(bigEndian: key), let limit = UInt768(bigEndian: largest), UInt768(1) < other, other < limit else {
            throw Failure(reason: .badKey)
        }
        secret = Data(Self.field.power(other, randomness.exponent).bigEndian)
        if let torrent { try makeKeys(torrent) }
    }

    private mutating func makeKeys(_ torrent: Digest20) throws(Failure) {
        let initiators = RC4(key: Self.hash("keyA", secret, torrent.bytes), discarding: 1_024)
        let receivers = RC4(key: Self.hash("keyB", secret, torrent.bytes), discarding: 1_024)
        guard let initiators, let receivers else { throw Failure(reason: .unavailable) }
        (outgoing, incoming) = isInitiator ? (initiators, receivers) : (receivers, initiators)
    }

    private func request() throws(Failure) -> Data {
        guard let torrent, let outgoing else { throw Failure(reason: .unavailable) }
        let offered: Methods = allowsPlaintext ? [.rc4, .plaintext] : .rc4
        let mask = Self.hash("req3", secret)
        let name = Data(zip(Self.hash("req2", torrent.bytes), mask).map { $0 ^ $1 })
        let head = Self.verification + Self.bytes(offered.rawValue) + Self.bytes(UInt16(randomness.innerPadding.count)) + randomness.innerPadding
        return Self.hash("req1", secret) + name + outgoing.apply(head + Self.bytes(UInt16(greeting.count)) + greeting)
    }

    private mutating func finish(_ method: Methods, initialPayload: Int) {
        step = .done
        guard let outgoing, let incoming, let torrent = torrent ?? named else { return }
        result = Result(method: method, infoHash: torrent, outgoing: outgoing, incoming: incoming, initialPayload: initialPayload, rest: buffer)
        buffer = Data()
    }

    private mutating func take(_ count: Int) -> Data? {
        guard buffer.count >= count else { return nil }
        defer { buffer = Data(buffer.dropFirst(count)) }
        return Data(buffer.prefix(count))
    }

    private mutating func takeEncrypted(_ count: Int) throws(Failure) -> Data? {
        guard let incoming else { throw Failure(reason: .unavailable) }
        return take(count).map(incoming.apply)
    }

    private static func padding(_ bytes: Data) throws(Failure) -> Int {
        let count = Int(integer(bytes))
        guard count <= maximumPadding else { throw Failure(reason: .oversizedPadding) }
        return count
    }

    private static func integer(_ bytes: Data) -> UInt32 { bytes.reduce(0) { $0 << 8 | UInt32($1) } }
    private static func bytes(_ value: some FixedWidthInteger) -> Data { withUnsafeBytes(of: value.bigEndian) { Data($0) } }

    private static func hash(_ label: String, _ parts: Data...) -> Data {
        var hasher = Insecure.SHA1()
        hasher.update(data: Data(label.utf8))
        for part in parts { hasher.update(data: part) }
        return Data(hasher.finalize())
    }
}
