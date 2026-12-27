import Foundation
import MacDMModels
import MacDMTestSupport
import Testing
@testable import MacDMTorrent

private func decode(_ text: String) throws(BencodeError) -> Bencode { try BencodeDecoder.decode(Data(text.utf8)) }

/// A small generator with a fixed seed, so that a failure can be repeated.
struct SeededGenerator: RandomNumberGenerator {
    var state: UInt64
    mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var z = state
        z = (z ^ z >> 30) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ z >> 27) &* 0x94D0_49BB_1331_11EB
        return z ^ z >> 31
    }
}

@Test func T1_bencodeRoundTrip() throws {
    let value = Bencode.object([
        "zeta": .integer(.min), "alpha": .integer(.max), "zero": .integer(0), "list": .list([.string(""), .list([]), .object([:])]),
        "bytes": .bytes(Data([0, 255, 10])), "a": .integer(-1),
    ])
    let data = value.encoded()
    #expect(try BencodeDecoder.decode(data) == value)
    #expect(data.starts(with: Data("d1:ai-1e5:alpha".utf8)))
    #expect(try decode("d3:cow3:moo4:spam4:eggse") == .object(["cow": .string("moo"), "spam": .string("eggs")]))
    // Not sorted, which happens; the original bytes are what gets hashed.
    #expect(try decode("d1:b0:1:a0:e")["a"] == .string(""))
    #expect(try BencodeDecoder.decodePrefix(Data("i5eRAW".utf8)).length == 3)
    let nested = try BencodeDecoder.decodeDictionary(Data("d1:ai1e4:infod1:x0:ee".utf8), limit: 100)
    #expect(nested.ranges[Data("info".utf8)] == 13..<20)
}

@Test func T1_bencodeRejectsWhatIsNotCanonical() {
    let cases: [(String, BencodeError)] = [
        ("i01e", .invalidInteger), ("i-0e", .invalidInteger), ("i-01e", .invalidInteger), ("ie", .invalidInteger), ("i-e", .invalidInteger),
        ("i00e", .invalidInteger), ("i+1e", .invalidInteger), ("i1.5e", .invalidInteger), ("i 1e", .invalidInteger),
        ("i9223372036854775808e", .invalidInteger), ("i999999999999999999999999e", .invalidInteger),
        ("i5ei6e", .trailingData), ("4:spamx", .trailingData), ("", .truncated), ("i5", .truncated), ("5:abcd", .truncated), ("l", .truncated),
        ("d1:a", .truncated), ("d1:ae", .unexpectedByte), ("di1ei2ee", .invalidKey), ("d1:ai1e1:ai2ee", .duplicateKey), ("x", .unexpectedByte),
        ("05:hello", .invalidLength), ("9999999999:a", .invalidLength), ("999999999:a", .truncated), ("-1:a", .unexpectedByte),
        (String(repeating: "l", count: 101) + String(repeating: "e", count: 101), .tooDeep),
        (String(repeating: "d1:a", count: 101) + "i1e" + String(repeating: "e", count: 101), .tooDeep),
    ]
    for (text, error) in cases { #expect(throws: error, "\(text.prefix(40))") { try decode(text) } }
    #expect(throws: Never.self) { try decode(String(repeating: "l", count: 100) + String(repeating: "e", count: 100)) }
    #expect(throws: BencodeError.tooLarge) { try BencodeDecoder.decode(Data(count: 65_537)) }
    #expect(throws: BencodeError.tooManyValues) {
        try BencodeDecoder.decode(Data("l".utf8) + Data(String(repeating: "0:", count: 2_000_001).utf8), limit: 10 << 20)
    }
}

@Test func T2_bencodeFuzz() throws {
    var random = SeededGenerator(state: 42)
    let fixture = TorrentFixture.multiple("fuzz", [.init(["a", "b"], size: 40_000), .init(["c"], size: 10)], pieceLength: 16_384,
                                          trackers: [["http://t.invalid/a"], ["udp://u.invalid:1"]])
    let seeds = [fixture.metainfo, Data("d1:ad2:id20:abcdefghij0123456789e1:q4:ping1:t2:aa1:y1:qe".utf8),
                 Data("d8:intervali1800e5:peers12:abcdefghijkle".utf8)]
    var parsed = 0
    for round in 0..<20_000 {
        var bytes = [UInt8](seeds[round % seeds.count])
        for _ in 0...Int.random(in: 0..<4, using: &random) {
            let position = Int.random(in: 0..<bytes.count, using: &random)
            switch Int.random(in: 0..<5, using: &random) {
            case 0: bytes[position] = .random(in: .min ... .max, using: &random)
            case 1: bytes.remove(at: position)
            case 2: bytes.insert(contentsOf: "0123456789-ilde:".utf8.randomElement(using: &random).map { [$0] } ?? [], at: position)
            case 3: bytes.removeSubrange(position...)
            default: bytes.insert(contentsOf: bytes[position...].prefix(20), at: position)
            }
            if bytes.isEmpty { bytes = [0] }
        }
        let data = Data(bytes)
        let start = ContinuousClock.now
        if let value = try? BencodeDecoder.decode(data) {
            parsed += 1
            #expect(try BencodeDecoder.decode(value.encoded()) == value)
        }
        _ = try? Metainfo(torrentFile: data)
        _ = try? HTTPTracker.parse(data)
        #expect(ContinuousClock.now - start < .seconds(1))
    }
    #expect(parsed > 100)
}

// Info-hashes below were computed with Python's hashlib.
private let hashes40 = String(repeating: "A", count: 20) + String(repeating: "B", count: 20)
private func torrent(_ info: String, _ extra: String = "") -> Data { Data("d\(extra)4:info\(info)e".utf8) }

@Test func T3_metainfoSingleFile() throws {
    let info = "d6:lengthi20000e4:name5:a.bin12:piece lengthi16384e6:pieces40:\(hashes40)e"
    let parsed = try Metainfo(torrentFile: torrent(info, "8:announce15:http://a.test/x"))
    #expect(parsed.infoHash.hex == "61d09b5fa87277ddb6acb97c90d08f3ba70a1abf")
    #expect(parsed.isSingleFile && parsed.name == "a.bin" && parsed.totalLength == 20_000 && parsed.pieceCount == 2 && !parsed.isPrivate)
    #expect(parsed.trackers == [["http://a.test/x"]])

    // Keys out of order: the hash is over the bytes as they are.
    let unsorted = "d4:name5:a.bin6:lengthi20000e6:pieces40:\(hashes40)12:piece lengthi16384ee"
    #expect(try Metainfo(torrentFile: torrent(unsorted)).infoHash.hex == "9114a274a1824b8c5256241daaba927c9ccfab1b")

    // Written again and read again: the same torrent.
    let again = try Metainfo(torrentFile: parsed.torrentFile())
    #expect(again == parsed)
}

@Test func T3_metainfoMultipleFiles() throws {
    let info = "d5:filesld6:lengthi10000e4:pathl3:sub5:x.txteed6:lengthi6384e4:attr1:p4:pathl4:.pad4:6384eed6:lengthi5e4:pathl3:old1:?e"
        + "10:path.utf-8l3:new6:é.txteee4:name3:dir12:piece lengthi16384e6:pieces40:\(hashes40)7:privatei1ee"
    let parsed = try Metainfo(torrentFile: torrent(info))
    #expect(parsed.infoHash.hex == "71fc5911fe09e9e8ba0b9093ed1248bd05d75566")
    #expect(parsed.isPrivate && !parsed.isSingleFile && parsed.name == "dir")
    #expect(parsed.files.map(\.path) == [["sub", "x.txt"], [], ["new", "é.txt"]])
    #expect(parsed.files.map(\.offset) == [0, 10_000, 16_384])
    #expect(parsed.files.map(\.isPadding) == [false, true, false])
    #expect(parsed.state().files == [TorrentFile(path: ["sub", "x.txt"], length: 10_000), TorrentFile(path: ["new", "é.txt"], length: 5)])
    #expect(parsed.state().wantedBytes == 10_005)

    let geometry = PieceGeometry(parsed)
    #expect(geometry.spans(offset: 9_990, length: 6_399).map(\.file) == [0, 1, 2])
    #expect(geometry.pieces(ofFile: 2) == 1...1)
    #expect(geometry.size(of: 1) == 5)
}

@Test func T3_metainfoHybridAndVersion2() throws {
    let tree = "9:file treed5:a.bind0:d6:lengthi16384e11:pieces root32:\(String(repeating: "R", count: 32))eee"
    let hybrid = "d\(tree)6:lengthi16384e12:meta versioni2e4:name5:a.bin12:piece lengthi16384e6:pieces20:\(String(repeating: "C", count: 20))e"
    let both = try Metainfo(torrentFile: torrent(hybrid))
    #expect(both.infoHash.hex == "299c39d8da37ef68542be8efd28a451fbc993c31" && both.isHybrid && both.metaVersion == .hybrid)
    let pure = try Metainfo(torrentFile: torrent("d\(tree)12:meta versioni2e4:name5:a.bin12:piece lengthi16384ee"))
    #expect(pure.infoHash.v1 == nil && pure.pieceCount == 1 && pure.isSingleFile && pure.metaVersion == .v2)
    #expect(pure.v2?.roots == [Hash32(Data(repeating: UInt8(ascii: "R"), count: 32))])
}

@Test func T3_fixtureHashMatches() throws {
    let fixture = TorrentFixture.multiple("x", [.init(["a"], size: 100_000), .init(["b", "c"], size: 7)], trackers: [["udp://t.test:1"]], isPrivate: true)
    let parsed = try Metainfo(torrentFile: fixture.metainfo)
    #expect(parsed.infoHash.hex == fixture.infoHashHex)
    #expect(parsed.rawInfo == fixture.info)
    #expect(parsed.trackers == [["udp://t.test:1"]])
}

@Test func T4_unsafePathsAreRejected() {
    func files(_ paths: [[String]], name: String = "dir") -> Data {
        let list = paths.map { path in "d6:lengthi1e4:pathl" + path.map { "\($0.utf8.count):\($0)" }.joined() + "ee" }.joined()
        return torrent("d5:filesl\(list)e4:name\(name.utf8.count):\(name)12:piece lengthi16384e6:pieces20:\(String(repeating: "A", count: 20))e")
    }
    let long = String(repeating: "x", count: 250)
    let cases: [[[String]]] = [
        [["..", "a"]], [["a", ".."]], [["."]], [["", "etc"]], [["/etc/passwd"]], [["/"]], [[]], [["a", ""]],
        [["a"], ["A"]], [["é"], ["e\u{301}"]], [["STRASSE"], ["straße"]], [["a:b"], ["a-b"]], [["d", "x"], ["D", "X"]],
        [["a"], ["a", "b"]], [["A", "b"], ["a"]], [Array(repeating: long, count: 5)],
    ]
    for paths in cases { #expect(throws: EngineError.unsafePath, "\(paths)") { try Metainfo(torrentFile: files(paths)) } }
    for name in ["..", ".", "", "/abs"] { #expect(throws: EngineError.unsafePath, "\(name)") { try Metainfo(torrentFile: files([["a"]], name: name)) } }
    // A separator inside a component cannot leave the folder.
    #expect(throws: Never.self) {
        let parsed = try Metainfo(torrentFile: files([["a/../../b"], [".macdm-pad", "0"]], name: "x/../y"))
        #expect(parsed.name == "x-..-y")
        #expect(parsed.files.map(\.path) == [["a-..-..-b"], ["macdm-pad", "0"]])
    }
}

@Test func T4_damagedMetainfoIsRejected() {
    func info(length: String = "6:lengthi20000e", piece: String = "i16384e", pieces: String = "40:\(hashes40)", name: String = "4:name1:a") -> Data {
        torrent("d\(length)\(name)12:piece length\(piece)6:pieces\(pieces)e")
    }
    let twenty = String(repeating: "A", count: 20)
    let cases: [Data] = [
        info(piece: "i0e"), info(piece: "i-16384e"), info(piece: "i16385e"), info(piece: "i8192e"), info(piece: "i134217728e"), info(piece: "1:x"),
        info(pieces: "39:\(hashes40.dropLast())"), info(pieces: "20:\(twenty)"), info(pieces: "60:\(hashes40)\(twenty)"), info(pieces: "0:"), info(pieces: "i1e"),
        info(length: "6:lengthi0e"), info(length: "6:lengthi-1e"), info(length: "6:lengthi1099511627777e"), info(length: ""), info(name: ""),
        info(length: "5:filesld6:lengthi1e4:pathl1:aeee6:lengthi20000e"), info(length: "5:filesle"), info(length: "5:filesli1ee"),
        info(length: "5:filesld6:lengthi9223372036854775807e4:pathl1:aeed6:lengthi9223372036854775807e4:pathl1:beee"),
        Data("de".utf8), Data("d4:infoi1ee".utf8), Data("le".utf8), Data(), Data("<html>".utf8), info() + Data("x".utf8),
    ]
    for data in cases {
        #expect("\(String(decoding: data.prefix(80), as: UTF8.self))") {
            try Metainfo(torrentFile: data)
        } throws: { ($0 as? EngineError)?.code == "invalidTorrent" }
    }
}

@Test func magnetLinks() throws {
    let hex = "61d09b5fa87277ddb6acb97c90d08f3ba70a1abf"
    let link = try MagnetLink("magnet:?xt=urn:btih:\(hex.uppercased())&dn=A+b%2Fc%20d&tr=http%3A%2F%2Fa.test%2Fk%3Fp%3D1&tr.1=udp://b.test:80"
        + "&tr=wss://no.test&tr=udp://b.test:80&ws=https://w.test/x&x.pe=10.0.0.1:5&x.pe=[2001:db8::1]:6&x.pe=name.test:7&x.pe=1.2.3.4:0&junk&foo=bar")
    #expect(link.infoHash.hex == hex)
    #expect(link.displayName == "A b-c d")
    #expect(link.trackers == [["http://a.test/k?p=1"], ["udp://b.test:80"]])
    #expect(link.webSeeds == ["https://w.test/x"])
    #expect(link.peers.map(\.description) == ["10.0.0.1:5", "[2001:db8::1]:6"])

    // The same hash in base32, computed with Python's base64 module.
    let base32 = "MHIJWX5IOJ353NVMXF6JBUEPHOTQUGV7"
    #expect(try MagnetLink("MAGNET:?xt=urn:btih:\(base32)").infoHash.hex == hex)
    #expect(try MagnetLink("magnet:?xt=urn:btih:\(base32.lowercased())").infoHash.hex == hex)

    let v2 = String(repeating: "ab", count: 32)
    let second = try MagnetLink("magnet:?xt=urn:btmh:1220\(v2.uppercased())")
    #expect(second.infoHash.v1 == nil && second.infoHash.v2Hex == v2 && second.infoHash.hex == String(v2.prefix(40)))
    let both = try MagnetLink("magnet:?xt=urn:btmh:1220\(v2)&xt=urn:btih:\(hex)")
    #expect(both.infoHash.hex == hex && both.infoHash.v2Hex == v2)
    for link in [link, second, both] { #expect(InfoHash(link.state(uri: "")) == link.infoHash) }
    // Another hash function, and another length.
    for bad in ["magnet:?xt=urn:btmh:1120\(v2)", "magnet:?xt=urn:btmh:1220\(v2.dropLast(2))", "", "http://a.test", "magnet:?dn=x", "magnet:?xt=urn:btih:123", "magnet:?xt=urn:btih:\(hex)0", "magnet:?xt=urn:btih:\(String(repeating: "g", count: 40))"] {
        #expect("\(bad)") { try MagnetLink(bad) } throws: { ($0 as? EngineError)?.code == "invalidTorrent" }
    }
}

@Test func infoHashForms() throws {
    let v1 = try #require(Digest20(hex: String(repeating: "ab", count: 20)))
    let v2 = Data(repeating: 7, count: 32)
    #expect(InfoHash(v1: v1).wireHashes == [v1])
    let hybrid = try #require(InfoHash(v1: v1, v2: v2))
    #expect(hybrid.wire == v1 && hybrid.wireHashes == [v1, Digest20(v2.prefix(20))!])
    #expect(InfoHash(v2: v2)?.wire == Digest20(v2.prefix(20)))
    #expect(InfoHash(v2: Data(count: 20)) == nil)
    #expect(Digest20(hex: "zz" + String(repeating: "a", count: 38)) == nil)
}

@Test func bitfields() {
    #expect(Bitfield(count: 10, wire: Data([0xFF, 0xC0]))?.isComplete == true)
    #expect(Bitfield(count: 10, wire: Data([0xFF, 0xE0])) == nil)
    #expect(Bitfield(count: 10, wire: Data([0xFF])) == nil)
    var field = Bitfield(count: 10)
    field[9] = true
    field[10] = true
    field[-1] = true
    #expect(field.indexes == [9] && field.data == Data([0, 0x40]) && !field[10] && !field[-1])
    #expect(Bitfield(count: 10, filled: true).hasAny(notIn: field))
    #expect(!field.hasAny(notIn: Bitfield(count: 10, filled: true)))
}

@Test func peerAddresses() {
    #expect(PeerAddress(ip: [0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0xFF, 0xFF, 1, 2, 3, 4], port: 5)?.description == "1.2.3.4:5")
    let compact = Data([1, 2, 3, 4, 0, 80, 5, 6, 7, 8, 0, 0, 9, 9])
    #expect(PeerAddress.compact(compact, isIPv6: false, limit: 10).map(\.description) == ["1.2.3.4:80"])
    for text in ["127.0.0.1:80", "0.0.0.0:80", "224.0.0.1:80", "255.255.255.255:80", "1.2.3.4:0", "[::1]:80", "[::]:80", "[ff02::1]:80"] {
        #expect(PeerAddress(text)?.isUsablePeer == false, "\(text)")
    }
    for text in ["8.8.8.8:80", "192.168.1.2:80", "[2001:db8::1]:80"] { #expect(PeerAddress(text)?.isUsablePeer == true, "\(text)") }
    #expect(PeerAddress("host.test:80") == nil && PeerAddress("::1:80") == nil && PeerAddress("1.2.3.4") == nil && PeerAddress("1.2.3.4:99999") == nil)
}

@Test func clientNames() {
    #expect(PeerID(Data("-qB4520-abcdefghijkl".utf8))?.clientName == "qBittorrent 4.5.2")
    #expect(PeerID(Data("-TR4000-abcdefghijkl".utf8))?.clientName == "Transmission 4.0")
    #expect(PeerID(Data("M7-9-2--abcdefghijkl".utf8))?.clientName == "Unknown")
    #expect(PeerID(Data(repeating: 0xFF, count: 20))?.clientName == "Unknown")
    #expect(PeerID.random().clientName == "MacDM 1.0" && PeerID.random() != PeerID.random())
}
