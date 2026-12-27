import CryptoKit
import Foundation

/// A SHA-1 value.
struct Digest20: Hashable, Sendable {
    let bytes: Data

    init?(_ bytes: some Collection<UInt8>) {
        guard bytes.count == 20 else { return nil }
        self.bytes = Data(bytes)
    }

    init(sha1 data: Data) { bytes = Data(Insecure.SHA1.hash(data: data)) }

    /// 40 hex characters, either case.
    init?(hex: String) {
        let digits = Array(hex.utf8)
        guard digits.count == 40, digits.allSatisfy({ Character(UnicodeScalar($0)).isHexDigit }) else { return nil }
        self.init(stride(from: 0, to: 40, by: 2).compactMap {
            UInt8(String(decoding: digits[$0...($0 + 1)], as: UTF8.self), radix: 16)
        })
    }

    /// 32 base32 characters (RFC 4648), either case.
    init?(base32: String) {
        guard base32.utf8.count == 32 else { return nil }
        var output: [UInt8] = []
        var buffer: UInt32 = 0
        var bits = 0
        for byte in base32.uppercased().utf8 {
            let value: UInt8
            switch byte {
            case UInt8(ascii: "A")...UInt8(ascii: "Z"): value = byte - UInt8(ascii: "A")
            case UInt8(ascii: "2")...UInt8(ascii: "7"): value = byte - UInt8(ascii: "2") + 26
            default: return nil
            }
            buffer = (buffer & 0xFF) << 5 | UInt32(value)
            bits += 5
            if bits >= 8 {
                bits -= 8
                output.append(UInt8(truncatingIfNeeded: buffer >> UInt32(bits)))
            }
        }
        self.init(output)
    }

    var hex: String { bytes.map { String(format: "%02x", $0) }.joined() }
}

/// Identifies a torrent. Carries a version 1 hash, a version 2 hash (32 bytes), or, for a hybrid
/// torrent, both.
struct InfoHash: Hashable, Sendable {
    let v1: Digest20?
    /// SHA-256, 32 bytes.
    let v2: Data?

    init(v1: Digest20) {
        self.v1 = v1
        v2 = nil
    }

    init?(v1: Digest20? = nil, v2: Data) {
        guard v2.count == 32 else { return nil }
        self.v1 = v1
        self.v2 = v2
    }

    /// At least one of them must be there.
    init(checkedV1 v1: Digest20?, v2: Data?) {
        precondition(v1 != nil || v2?.count == 32)
        self.v1 = v1
        self.v2 = v2
    }

    /// What goes into handshakes, tracker requests, and DHT queries: 20 bytes each. A hybrid
    /// torrent is known under both.
    var wireHashes: [Digest20] {
        [v1, v2.flatMap { Digest20($0.prefix(20)) }].compactMap { $0 }
    }

    /// The preferred wire form. An `InfoHash` always has at least one.
    var wire: Digest20 { v1 ?? wireHashes[0] }

    /// Used in file names and `TorrentState.infoHash`.
    var hex: String { wire.hex }
}

/// 20 bytes, `-MD1000-` (`ClientIdentity`) and 12 random bytes for this app.
struct PeerID: Hashable, Sendable {
    let bytes: Data

    init?(_ bytes: some Collection<UInt8>) {
        guard bytes.count == 20 else { return nil }
        self.bytes = Data(bytes)
    }

    static func random() -> PeerID {
        PeerID(Array(ClientIdentity.peerIDPrefix.utf8) + (0..<12).map { _ in UInt8.random(in: .min ... .max) })!
    }

    /// Name and version of the client, for display.
    var clientName: String {
        let text = [UInt8](bytes)
        let version = text[3..<7]
        guard text[0] == UInt8(ascii: "-"), text[7] == UInt8(ascii: "-"),
              text[1..<3].allSatisfy({ (0x21...0x7E).contains($0) }),
              version.allSatisfy({ Character(UnicodeScalar($0)).isLetter || Character(UnicodeScalar($0)).isNumber })
        else { return "Unknown" }
        let code = String(decoding: text[1..<3], as: UTF8.self)
        let names = ["MD": "MacDM", "qB": "qBittorrent", "TR": "Transmission", "UT": "µTorrent", "UM": "µTorrent Mac",
                     "UW": "µTorrent Web", "DE": "Deluge", "LT": "libtorrent", "lt": "rTorrent", "AZ": "Vuze",
                     "BC": "BitComet", "BT": "BitTorrent", "KT": "KTorrent", "BI": "BiglyBT", "FD": "Free Download Manager",
                     "WW": "WebTorrent", "PI": "PicoTorrent", "TX": "Tixati", "XL": "Xunlei", "FL": "Folx"]
        var digits = version.map { String(UnicodeScalar($0)) }
        while digits.count > 2, digits.last == "0" { digits.removeLast() }
        return "\(names[code] ?? code) \(digits.joined(separator: "."))"
    }
}
