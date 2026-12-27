import CryptoKit
import Foundation
import MacDMModels
import MacDMTestSupport
import Testing
@testable import MacDMTorrent

private let kib: Int64 = 1024

/// What takes long: one after another, because tests in other modules measure real time.
@Suite(.serialized) struct Version2FormatTests {}

/// Layouts that are built three times: by the Python reference, by the test support, and parsed.
struct Layout: Sendable, CustomTestStringConvertible {
    var testDescription: String
    var files: [TorrentFixture.File]
    var pieceLength: Int

    static let all: [Layout] = [
        Layout(testDescription: "single file", files: [.init(["t"], size: 300 * kib + 7)], pieceLength: 65_536),
        Layout(testDescription: "single small file", files: [.init(["t"], size: 5)], pieceLength: 65_536),
        Layout(testDescription: "many small files", files: (0..<60).map { .init(["f\($0)"], size: Int64($0 * 731 + 1), seed: $0) }, pieceLength: 16_384),
        Layout(testDescription: "exactly one piece", files: [.init(["a"], size: 64 * kib), .init(["b"], size: 64 * kib, seed: 2)], pieceLength: 65_536),
        Layout(testDescription: "one byte over a piece", files: [.init(["a"], size: 64 * kib + 1), .init(["b"], size: 1)], pieceLength: 65_536),
        Layout(testDescription: "pieces of one block", files: [.init(["a"], size: 81 * kib), .init(["b"], size: 16 * kib + 1, seed: 3)], pieceLength: 16_384),
        Layout(testDescription: "empty files", files: [.init(["a"], size: 0), .init(["b"], size: 100), .init(["c", "d"], size: 0), .init(["e"], size: 200 * kib),
                                                       .init(["f"], size: 0)], pieceLength: 32_768),
        Layout(testDescription: "deep folders", files: [.init((0..<40).map { "d\($0)" } + ["x"], size: 40 * kib), .init(["d0", "d1", "y"], size: 90 * kib, seed: 2),
                                                        .init(["d0.txt"], size: 3), .init(["d0!"], size: 9)], pieceLength: 32_768),
        Layout(testDescription: "names beyond ASCII", files: [.init(["Größe.txt"], size: 20 * kib), .init(["日本語", "ファイル"], size: 70 * kib, seed: 4),
                                                             .init(["z"], size: 2), .init(["😀"], size: 1)], pieceLength: 16_384),
        Layout(testDescription: "same content twice", files: [.init(["a"], size: 100 * kib), .init(["b"], size: 100 * kib)], pieceLength: 32_768),
    ]
}

/// Bencode by hand, for damaged torrents.
private func text(_ value: String) -> Data { Data("\(value.utf8.count):\(value)".utf8) }

extension Version2FormatTests {
    @Test(arguments: Layout.all, [TorrentFixture.Version.v2, .hybrid])
    func T37_theReferenceTheBuilderAndTheParserAgree(_ layout: Layout, _ version: TorrentFixture.Version) async throws {
        let fixture = TorrentFixture.version2("t", layout.files, version, pieceLength: layout.pieceLength)
        let folder = try TemporaryDirectory()
        let reference = try await Version2Reference.build(try writeExactly(fixture, to: folder.url), version, pieceLength: layout.pieceLength)
        // Only the outcome, not megabytes of digits, when they differ.
        let (sameInfo, sameTorrent) = (hex(fixture.info) == reference.info, hex(fixture.metainfo) == reference.torrent)
        #expect(sameInfo && sameTorrent)
        #expect(fixture.infoHashV2Hex == reference.v2)

        let parsed = try Metainfo(torrentFile: fixture.metainfo)
        #expect(parsed.infoHash.v2Hex == reference.v2 && parsed.infoHash.v1?.hex == reference.v1)
        #expect(parsed.isHybrid == (version == .hybrid) && parsed.filesWithoutLayer.isEmpty)
        let visible = parsed.visibleFiles
        #expect(visible.map { parsed.files[$0].path } == reference.files.map(\.path))
        #expect(visible.map { parsed.files[$0].length } == reference.files.map(\.length))
        #expect(visible.map { parsed.v2?.roots[$0]?.hex ?? "" } == reference.files.map(\.root))
        let layers = try #require(parsed.v2?.layers)
        #expect(Dictionary(uniqueKeysWithValues: layers.map { ($0.key.hex, hex(Hash32.joined($0.value))) }) == reference.layers)
        let sameAgain = hex(parsed.torrentFile()) == reference.torrent
        #expect(sameAgain)
        #expect(parsed.state().infoHashV2 == reference.v2 && parsed.state().metaVersion == (version == .hybrid ? .hybrid : .v2))

        // Every piece of the real content is right, and wrong with one bit changed.
        let geometry = PieceGeometry(parsed)
        let map = try #require(parsed.version2Map)
        let verifier = MerklePieceVerifier(parsed, try #require(parsed.v2), map, geometry)
        #expect(map.files.reduce(0) { $0 + $1.pieceCount } == geometry.pieceCount)
        for piece in 0..<geometry.pieceCount {
            var data = fixture.data(offset: geometry.offset(of: piece), length: geometry.size(of: piece))
            #expect(verifier.check(piece: piece, [data]) == .valid(node: nil))
            #expect(verifier.check(piece: piece, [data.prefix(5), data.dropFirst(5)]) == .valid(node: nil))
            data[data.count / 2] ^= 1
            guard case .wrong(let leaves?) = verifier.check(piece: piece, [data]) else {
                Issue.record("a changed piece was not recognised")
                continue
            }
            #expect(leaves.count == geometry.blockCount(of: piece))
        }
    }
}

/// `URL` and `FileManager` decompose accented letters in file names; the reference must see the names
/// as they are in the torrent.
private func writeExactly(_ fixture: TorrentFixture, to folder: URL) throws -> URL {
    let root = folder.path(percentEncoded: false) + "/" + fixture.name
    for file in fixture.files where !file.isPadding {
        let components = fixture.isSingleFile ? [] : file.path
        var path = root
        for component in components {
            mkdir(path, 0o755)
            path += "/" + component
        }
        let descriptor = open(path, O_WRONLY | O_CREAT | O_EXCL, 0o644)
        guard descriptor >= 0 else { throw POSIXError(.EIO) }
        try FileHandle(fileDescriptor: descriptor, closeOnDealloc: true).write(contentsOf: file.content.data(0..<file.content.size))
    }
    return URL(filePath: root)
}

private func hex(_ data: Data) -> String { data.map { String(format: "%02x", $0) }.joined() }

@Test func treesArePaddedWithZeros() async throws {
    let sizes = [1, 16_383, 16_384, 16_385, 32_768, 32_769, 49_152, 81_920, 81_921, 147_456, 1_000_000]
    let roots = try await Version2Reference.roots(ofSizes: sizes)
    for (size, root) in zip(sizes, roots) {
        let leaves = MerkleTree.leaves([Data(repeating: UInt8(ascii: "a"), count: size)])
        #expect(MerkleTree(leaves).root.hex == root, "\(size)")
    }
    // Written out: the fourth leaf is 32 zero bytes, not a hash of anything.
    func sha(_ data: Data) -> Data { Data(SHA256.hash(data: data)) }
    let blocks = [Data(repeating: 1, count: 16_384), Data(repeating: 2, count: 16_384), Data([3])]
    let expected = sha(sha(sha(blocks[0]) + sha(blocks[1])) + sha(sha(blocks[2]) + Data(count: 32)))
    #expect(MerkleTree(MerkleTree.leaves(blocks)).root.data == expected)
    #expect(MerkleTree.paddingHashes[1].data == sha(Data(count: 64)))
    // A tree over pieces gives the same root as one over blocks.
    let leaves = (0..<37).map { Hash32(sha256: Data([UInt8($0)])) }
    let pieces = stride(from: 0, to: 37, by: 8).map { MerkleTree(Array(leaves[$0..<min($0 + 8, 37)]), width: 8).root }
    #expect(MerkleTree(pieces, base: 3).root == MerkleTree(leaves).root)
    #expect(MerkleTree.height(1) == 0 && MerkleTree.height(2) == 1 && MerkleTree.height(3) == 2 && MerkleTree.height(512) == 9 && MerkleTree.height(513) == 10)
}

private func file(_ length: String = "i5e", root: String? = String(repeating: "R", count: 32), extra: String = "") -> String {
    "d0:d\(extra)6:length\(length)\(root.map { "11:pieces root\($0.utf8.count):\($0)" } ?? "")ee"
}

private func version2(_ tree: String, pieceLength: String = "i16384e", version: String = "i2e", name: String = "dir", more: String = "",
                      layers: String? = "de") -> Data {
    Data("d4:infod9:file tree\(tree)12:meta version\(version)4:name\(name.utf8.count):\(name)12:piece length\(pieceLength)\(more)e\(layers.map { "12:piece layers\($0)" } ?? "")e".utf8)
}

@Test func T4_unsafePathsInAFileTreeAreRejected() {
    func tree(_ names: [String]) -> String { "d" + names.map { "\($0.utf8.count):\($0)\(file())" }.joined() + "e" }
    let long = String(repeating: "x", count: 250)
    var deep = file()
    for _ in 0..<5 { deep = "d250:\(long)\(deep)e" }
    for names in [[".."], ["."], ["/etc"], ["/"], ["a", "A"], ["é", "e\u{301}"], ["STRASSE", "straße"], ["a:b", "a-b"]] {
        #expect(throws: EngineError.unsafePath, "\(names)") { try Metainfo(torrentFile: version2(tree(names))) }
    }
    #expect(throws: EngineError.unsafePath) { try Metainfo(torrentFile: version2(deep)) }
    #expect(throws: EngineError.unsafePath) { try Metainfo(torrentFile: version2("d1:ad2:..\(file())ee")) }
    // A file and a folder whose names differ only in case.
    #expect(throws: EngineError.unsafePath) { try Metainfo(torrentFile: version2("d1:A\(file())1:ad1:b\(file())ee")) }
    #expect(throws: EngineError.unsafePath) { try Metainfo(torrentFile: version2(tree(["a"]), name: "..")) }
    #expect(throws: Never.self) {
        let parsed = try Metainfo(torrentFile: version2(tree(["a/../../b", ".macdm-pad"])))
        #expect(Set(parsed.files.filter { !$0.isPadding }.map(\.path)) == [["a-..-..-b"], ["macdm-pad"]])
    }
}

@Test func T4_damagedVersion2TorrentsAreRejected() throws {
    let one = "d1:a\(file())e"
    let big = "d1:a\(file("i20000e"))e"
    let cases: [Data] = [
        version2(one, pieceLength: "i8192e"), version2(one, pieceLength: "i16385e"), version2(one, pieceLength: "i0e"), version2(one, version: "i3e"),
        version2("de"), version2("le"), version2("i1e"), version2(file()), version2("d1:ai1ee"), version2("d1:a\(file("i-1e"))e"),
        version2("d1:a\(file(root: nil))e"), version2("d1:a\(file(root: "short"))e"), version2("d1:a\(file("1:x"))e"), version2("d1:ad0:le1:x\(file())ee"),
        // A file and a folder in one, only empty files, only folders, padding, a link with content.
        version2("d1:ad0:d6:lengthi0ee1:x\(file())ee"), version2("d1:a\(file("i0e", root: nil))e"), version2("d1:adee"),
        version2("d1:a\(file(extra: "4:attr1:p"))e"), version2("d1:a\(file(extra: "4:attr1:l"))e"),
        version2("d1:a\(file("i1099511627777e"))e"), version2("d1:a\(file("i9223372036854775807e"))1:b\(file("i9223372036854775807e"))e"),
        // Far more pieces than a torrent file can describe.
        version2("d1:a\(file("i1099511627776e"))e"),
        // The piece layer: absent, of the wrong length, wrong.
        version2(big), version2(big, layers: nil), version2(big, layers: "le"), version2(big, layers: "d32:\(String(repeating: "R", count: 32))32:\(String(repeating: "x", count: 32))e"),
        version2(big, layers: "d32:\(String(repeating: "R", count: 32))64:\(String(repeating: "x", count: 64))e"),
        version2(big, layers: "d32:\(String(repeating: "R", count: 32))5:xxxxxe"), version2(big, layers: "d32:\(String(repeating: "R", count: 32))i1ee"),
        // Version 1 keys without piece hashes.
        version2(one, more: "").replacing("d9:file tree", with: "d5:filesle9:file tree"),
    ]
    for (index, data) in cases.enumerated() {
        #expect("\(index)") { try Metainfo(torrentFile: data) } throws: { ($0 as? EngineError)?.code == "invalidTorrent" }
    }
    // Our own copy after a magnet link may lack them, but not contradict the root.
    #expect(try Metainfo(torrentFile: version2(big), isStored: true).filesWithoutLayer.count == 1)
    #expect(throws: EngineError.self) { try Metainfo(torrentFile: cases[cases.count - 4], isStored: true) }
    // Links and empty folders are left out.
    let parsed = try Metainfo(torrentFile: version2("d1:a\(file())1:bde1:c\(file("i0e", root: nil, extra: "4:attr1:l"))1:d\(file("i0e", root: nil))e"))
    #expect(parsed.state().files.map(\.path) == [["a"], ["d"]])
    // One file at the top with another name than the torrent lies in a folder.
    #expect(try !Metainfo(torrentFile: version2(one)).isSingleFile && Metainfo(torrentFile: version2(one, name: "a")).isSingleFile)
}

@Test func aHybridWithTwoFileListsIsRejected() throws {
    let files: [TorrentFixture.File] = [.init(["a"], size: 20_000), .init(["b"], size: 30_000, seed: 2)]
    let good = TorrentFixture.version2("t", files, .hybrid, pieceLength: 32_768)
    #expect(throws: Never.self) { try Metainfo(torrentFile: good.metainfo) }
    func change(_ from: String, _ to: String) -> Data { good.metainfo.replacing(from, with: to) }
    let changed = [
        // Another name, another length (the padding makes up for it), another order.
        change("lengthi20000e4:pathl1:a", "lengthi20000e4:pathl1:c"),
        change("lengthi20000e4:pathl1:a", "lengthi19999e4:pathl1:a").replacing("lengthi12768e", with: "lengthi12769e"),
        change("4:pathl1:aeed", "4:pathl1:beed").replacing("4:pathl1:beee", with: "4:pathl1:aeee"),
        // A file that the version 1 part does not have.
        change("d1:ad0:", "d1:Zd0:d6:lengthi0eee1:ad0:"),
        // Not at a piece boundary, though there are as many pieces.
        change("lengthi12768e", "lengthi12767e"),
    ]
    for (index, data) in changed.enumerated() { #expect(throws: EngineError.hybridMismatch, "\(index)") { try Metainfo(torrentFile: data) } }
    // Padding after the last file is allowed.
    let info = change("4:pathl1:beee", "4:pathl1:beed4:attr1:p6:lengthi2768e4:pathl4:.pad4:2768eee")
    #expect(try Metainfo(torrentFile: info).pieceCount == 2)
    // Padding that takes whole pieces is not: nobody could check those.
    let more = change("4:pathl1:beee", "4:pathl1:beed4:attr1:p6:lengthi35536e4:pathl4:.pad5:35536eee").replacing("6:pieces40:", with: "6:pieces60:" + String(repeating: "x", count: 20))
    #expect(throws: EngineError.hybridMismatch) { try Metainfo(torrentFile: more) }
}

private extension Data {
    func replacing(_ old: String, with new: String) -> Data {
        guard let range = range(of: Data(old.utf8)) else {
            Issue.record("\(old) is not there")
            return self
        }
        return self[..<range.lowerBound] + Data(new.utf8) + self[range.upperBound...]
    }
}

extension Version2FormatTests {
    @Test func fileTreeFuzz() throws {
        var random = SeededGenerator(state: 52)
        let layout = Layout.all[6]
        let seeds = [TorrentFixture.Version.v2, .hybrid].map { TorrentFixture.version2("t", layout.files, $0, pieceLength: layout.pieceLength).metainfo }
            + [version2("d1:ad1:bd1:c\(file())ee1:d\(file("i0e", root: nil))e")]
        var accepted = 0
        for round in 0..<20_000 {
            var bytes = [UInt8](seeds[round % seeds.count])
            for _ in 0...Int.random(in: 0..<3, using: &random) {
                let position = Int.random(in: 0..<bytes.count, using: &random)
                switch Int.random(in: 0..<5, using: &random) {
                case 0: bytes[position] = .random(in: .min ... .max, using: &random)
                case 1: bytes.remove(at: position)
                case 2: bytes.insert(contentsOf: ["0:d", "de", "i9e", "2:..", "e", "9"].randomElement(using: &random)!.utf8, at: position)
                case 3: bytes[position] = "0123456789".utf8.randomElement(using: &random)!
                default: bytes.insert(contentsOf: bytes[position...].prefix(40), at: position)
                }
            }
            for isStored in [false, true] {
                guard let parsed = try? Metainfo(torrentFile: Data(bytes), isStored: isStored) else { continue }
                accepted += 1
                // Whatever is accepted holds together.
                let geometry = PieceGeometry(parsed)
                #expect((0..<geometry.pieceCount).allSatisfy { geometry.size(of: $0) > 0 && geometry.size(of: $0) <= geometry.fullSize(of: $0) })
                #expect(parsed.files.allSatisfy { $0.isPadding || !$0.path.isEmpty && !$0.path.contains("..") })
                if let map = parsed.version2Map { #expect(map.files.reduce(0) { $0 + $1.pieceCount } == parsed.pieceCount) }
            }
        }
        #expect(accepted > 100)
    }
}

// MARK: Proofs and messages

/// A file of `count` blocks and its tree in the test support.
private func tree(_ count: Int, seed: UInt8 = 0) -> TestMerkleTree { TestMerkleTree((0..<count).map { Data([seed, UInt8($0 & 0xFF), UInt8($0 >> 8)]) }) }

private func question(_ request: HashRequest) -> (layer: Int, index: Int, length: Int, proofLayers: Int) {
    (request.baseLayer, request.index, request.length, request.proofLayers)
}

@Test func proofsLeadToTheRoot() throws {
    for count in [2, 3, 5, 8, 33, 700] {
        let tree = tree(count)
        let root = try #require(Hash32(tree.root))
        let height = tree.layers.count - 1
        for base in 0..<height {
            for bits in 1...min(9, height - base) {
                let request = HashRequest(root: root, baseLayer: base, index: ((1 << (height - base - bits)) - 1) << bits, length: 1 << bits, proofLayers: height - base - 1)
                #expect(request.fits(height: height))
                let answer = try #require(Hash32.list(tree.answer(layer: base, index: request.index, length: request.length, proofLayers: request.proofLayers)))
                #expect(answer.count == request.hashCount)
                #expect(request.climb(answer) == root, "\(count) \(request)")
            }
        }
    }
    let root = Hash32.zero
    for bad in [HashRequest(root: root, baseLayer: 0, index: 0, length: 1, proofLayers: 0), .init(root: root, baseLayer: 0, index: 0, length: 1_024, proofLayers: 0),
                .init(root: root, baseLayer: 0, index: 2, length: 4, proofLayers: 0), .init(root: root, baseLayer: 0, index: 0, length: 6, proofLayers: 0),
                .init(root: root, baseLayer: 0, index: 8, length: 8, proofLayers: 0), .init(root: root, baseLayer: 3, index: 0, length: 2, proofLayers: 0),
                .init(root: root, baseLayer: 0, index: 0, length: 2, proofLayers: 3)] {
        #expect(!bad.fits(height: 3), "\(bad)")
    }
}

extension Version2FormatTests {
    @Test func T42_proofFuzz() throws {
        var random = SeededGenerator(state: 42)
        let trees = [2, 3, 7, 64, 700, 1_500].map { tree($0) }
        for _ in 0..<20_000 {
            let tree = trees.randomElement(using: &random)!
            let height = tree.layers.count - 1
            let base = Int.random(in: 0..<height, using: &random)
            let bits = Int.random(in: 1...min(9, height - base), using: &random)
            let index = Int.random(in: 0..<(1 << (height - base - bits)), using: &random) << bits
            var request = HashRequest(root: Hash32(tree.root)!, baseLayer: base, index: index, length: 1 << bits, proofLayers: height - base - 1)
            var hashes = Hash32.list(tree.answer(layer: base, index: index, length: 1 << bits, proofLayers: height - base - 1))!
            #expect(request.climb(hashes) == request.root)
            // One change of the hashes: never accepted.
            let place = Int.random(in: 0..<hashes.count, using: &random)
            let before = hashes
            switch Int.random(in: 0..<4, using: &random) {
            case 0:
                var data = hashes[place].data
                data[Int.random(in: 0..<32, using: &random)] ^= 1 << UInt8.random(in: 0..<8, using: &random)
                hashes[place] = Hash32(data)!
            case 1: hashes.remove(at: place)
            case 2: hashes.insert(hashes[place], at: place)
            default: hashes.swapAt(place, Int.random(in: 0..<hashes.count, using: &random))
            }
            if hashes != before { #expect(request.climb(hashes) != request.root) }
            // Numbers of any size in the request: no crash.
            request.baseLayer = [0, 1, 48, 49, 63, 64, 1 << 31, 0xFFFF_FFFF].randomElement(using: &random)!
            request.index = Int(UInt32.random(in: .min ... .max, using: &random))
            request.length = [0, 1, 2, 3, 512, 1_024, 1 << 31, 0xFFFF_FFFF].randomElement(using: &random)!
            request.proofLayers = [0, 1, 47, 48, 49, 0xFFFF_FFFF].randomElement(using: &random)!
            _ = request.climb(hashes)
            _ = request.fits(height: height)
            #expect(request.hashCount >= 0)
        }
    }
}

@Test func hashMessages() throws {
    let request = HashRequest(root: Hash32(sha256: Data([1])), baseLayer: 4, index: 512, length: 512, proofLayers: 11)
    #expect(request.hashCount == 515)
    let hashes = Data(repeating: 7, count: 515 * 32)
    let messages: [PeerMessage] = [.hashRequest(request), .hashes(request, hashes), .hashReject(request)]
    var parser = PeerMessageParser()
    let bytes = messages.reduce(into: Data()) { $0 += $1.encoded }
    #expect(messages[0].encoded.prefix(5) == Data([0, 0, 0, 49, 21]) && messages[0].encoded.count == 53)
    #expect(messages[0].encoded.suffix(16) == Data([0, 0, 0, 4, 0, 0, 2, 0, 0, 0, 2, 0, 0, 0, 0, 11]))
    var received: [PeerMessage] = []
    for byte in bytes {
        parser.append(Data([byte]))
        received += try parser.messages()
    }
    #expect(received == messages)

    #expect(PeerCapabilities.version2.reserved == Data([0, 0, 0, 0, 0, 0, 0, 0x10]))
    // More than 512 hashes with every proof there can be, and requests of the wrong size.
    for bad in [Data([0, 0, 0x50, 0, 22]), Data([0, 0, 0, 48, 21]) + Data(count: 47), Data([0, 0, 0, 50, 23]) + Data(count: 49), Data([0, 0, 0, 20, 22]) + Data(count: 19)] {
        var parser = PeerMessageParser()
        parser.append(bad)
        #expect(throws: PeerProtocolError.self) { try parser.messages() }
    }
}

extension Version2FormatTests {
    @Test func hashMessageFuzz() {
        var random = SeededGenerator(state: 21)
        for _ in 0..<20_000 {
            var body = Data([UInt8.random(in: 21...23, using: &random)]) + Data((0..<48).map { _ in UInt8.random(in: .min ... .max, using: &random) })
            if Bool.random(using: &random) { body += Data(count: Int.random(in: 0..<200, using: &random)) }
            if Bool.random(using: &random) { body = body.prefix(Int.random(in: 1...body.count, using: &random)) }
            var parser = PeerMessageParser()
            parser.append(ScriptedPeer.word(UInt32(body.count)) + body)
            guard let messages = try? parser.messages() else { continue }
            for case .hashes(let request, let data) in messages { _ = request.climb(Hash32.list(data) ?? []) }
        }
    }
}

@Test func hashRequestsMoveOnWhenRefused() throws {
    let root = Hash32(sha256: Data([1]))
    let map = Version2Map([.init(path: ["a"], length: 5_000 * 32_768, offset: 0, isPadding: false)], roots: [root], pieceLength: 32_768)
    let file = map.files[0]
    let requests = HashRequester.layerRequests(file)
    // 5,000 pieces, 512 at a time; the tree over them has 8,192 leaves, one layer above the blocks.
    #expect(requests.count == 10 && requests.allSatisfy { $0.length == 512 && $0.baseLayer == 1 && $0.proofLayers == 12 && $0.fits(height: file.height) })
    #expect(HashRequester.blockRequests(file, piece: 4_999, blocks: 2) == [HashRequest(root: root, baseLayer: 0, index: 9_998, length: 2, proofLayers: 0)])

    var requester = HashRequester()
    for request in requests { requester.add(request, for: .layer(root)) }
    let everyone = { (_: SourceID, _: Int) in true }
    let first = requester.next([1, 2], .zero, has: everyone)
    #expect(first.count == 8 && first.count { $0.peer == 1 } == 4)
    #expect(requester.next([1, 2], .seconds(1), has: everyone).isEmpty)
    // A rejection goes to the other peer at once, when it has room.
    let mine = first.filter { $0.peer == 1 }.map(\.request), other = first.filter { $0.peer == 2 }.map(\.request)
    #expect(requester.answered(other[0], by: 2) == .wanted([.layer(root)]))
    requester.finish(other[0])
    #expect(requester.answered(mine[0], by: 1) == .wanted([.layer(root)]))
    requester.refuse(mine[0], 1, .seconds(2))
    let second = requester.next([1, 2], .seconds(2), has: everyone)
    #expect(second.contains { $0.peer == 2 && $0.request == mine[0] })
    #expect(!second.contains { $0.peer == 1 && $0.request == mine[0] })
    // Silence counts as a rejection; the answer may still come, and is then ignored.
    let third = requester.next([1, 2, 3], .seconds(16), has: everyone)
    #expect(third.contains { $0.peer == 3 })
    #expect(requester.answered(mine[1], by: 1) == .ignored)
    // Asked again only after a pause.
    #expect(requester.count == 9)
    for _ in 0..<100 { #expect(requester.answered(.init(root: root, baseLayer: 0, index: 0, length: 2, proofLayers: 0), by: 9) == .ignored) }
    #expect(requester.answered(.init(root: root, baseLayer: 0, index: 0, length: 2, proofLayers: 0), by: 9) == .abusive)

    var blocks = HashRequester()
    let block = HashRequester.blockRequests(file, piece: 7, blocks: 2)[0]
    blocks.add(block, for: .blocks(piece: 7))
    #expect(blocks.isHopeless(piece: 7, [1], .zero) { _, _ in false })
    #expect(!blocks.isHopeless(piece: 7, [1], .zero, has: everyone))
    #expect(blocks.next([1], .zero, has: everyone).count == 1)
    #expect(!blocks.isHopeless(piece: 7, [], .zero, has: everyone))
    blocks.gone(1)
    #expect(blocks.isHopeless(piece: 7, [], .zero, has: everyone))
    blocks.remove(.blocks(piece: 7))
    #expect(blocks.isEmpty)
}

@Test func theHashServerAnswersLikeTheReference() async throws {
    let files: [TorrentFixture.File] = [.init(["a"], size: 1_000_001), .init(["b"], size: 50_000, seed: 2), .init(["c"], size: 9, seed: 3)]
    let fixture = TorrentFixture.version2("t", files, pieceLength: 65_536)
    let folder = try TemporaryDirectory()
    try fixture.write(to: folder.url)
    let parsed = try Metainfo(torrentFile: fixture.metainfo)
    let storage = TorrentStorage(geometry: PieceGeometry(parsed), layout: FileLayout(directory: folder.url.path(percentEncoded: false), root: "t", metainfo: parsed,
                                                                                    wanted: parsed.files.map { _ in true }), isWritable: false)
    _ = try await storage.prepare()
    var verified = Bitfield(count: parsed.pieceCount, filled: true)
    verified[3] = false
    let map = try #require(parsed.version2Map)
    var source = HashServer.Source(map: map, geometry: PieceGeometry(parsed), layers: parsed.v2?.layers ?? [:], verified: verified, storage: storage)
    let server = HashServer()
    var answered = 0, rejected = 0
    for (file, content) in zip(map.files, files) {
        let tree = TestMerkleTree(content.content)
        #expect(tree.root == file.root.data && tree.layers.count - 1 == file.height)
        for base in 0..<file.height {
            for bits in 1...(file.height - base) {
                for start in 0..<(1 << (file.height - base - bits)) {
                    for proof in [0, file.height - base - 1] {
                        let request = HashRequest(root: file.root, baseLayer: base, index: start << bits, length: 1 << bits, proofLayers: proof)
                        let answer = await server.answer(request, source)
                        if base > 0, base < file.pieceHeight {
                            #expect(answer == nil)
                            continue
                        }
                        guard let answer else {
                            // Only what needs the blocks of the piece that is missing.
                            #expect(base < file.pieceHeight && file.index == 0 && request.index << base < 16 && (request.index + request.length) << base > 12
                                || proof > 0 && base < file.pieceHeight && file.index == 0 && (request.index << base) / 4 == 3)
                            rejected += 1
                            continue
                        }
                        #expect(Hash32.joined(answer) == tree.answer(layer: base, index: request.index, length: request.length, proofLayers: proof), "\(question(request))")
                        answered += 1
                    }
                }
            }
        }
    }
    #expect(answered > 100 && rejected > 0)
    // Counted by the blocks that have to be read.
    let root = map.files[0].root
    #expect(HashServer.cost(HashRequest(root: root, baseLayer: 0, index: 0, length: 2, proofLayers: 0), map) == 4)
    #expect(HashServer.cost(HashRequest(root: root, baseLayer: 0, index: 0, length: 32, proofLayers: 0), map) == 32)
    #expect(HashServer.cost(HashRequest(root: root, baseLayer: 2, index: 0, length: 2, proofLayers: 0), map) == 2)
    #expect(await server.answer(HashRequest(root: .zero, baseLayer: 0, index: 0, length: 2, proofLayers: 0), source) == nil)
    #expect(await server.answer(HashRequest(root: map.files[0].root, baseLayer: 0, index: 0, length: 1_024, proofLayers: 0), source) == nil)
    source.layers = [:]
    #expect(await HashServer().answer(HashRequest(root: map.files[0].root, baseLayer: 2, index: 0, length: 2, proofLayers: 0), source) == nil)
    await storage.closeFiles()
}

@Test func onlyWrongBlocksAreFetchedAgain() throws {
    let fixture = TorrentFixture.version2("t", [.init(["t"], size: 65_536)], pieceLength: 65_536)
    let geometry = PieceGeometry(try Metainfo(torrentFile: fixture.metainfo))
    var picker = PiecePicker(geometry: geometry, verified: Bitfield(count: 1), priorities: [0])
    let all = Bitfield(count: 1, filled: true)
    picker.addSource(all)
    picker.addSource(all)
    var completed: PiecePicker.CompletedPiece?
    for (index, block) in picker.pick(for: 1, have: all, count: 4).enumerated() {
        if case .accepted(_, let piece?) = picker.receive(block, Data(repeating: UInt8(index), count: block.length), from: 1) { completed = piece }
    }
    picker.blocksFailed(try #require(completed), wrong: [2])
    #expect(!picker.isComplete && picker.bufferedBytes == 65_536)
    // Not from the one who sent it wrong.
    #expect(picker.pick(for: 1, have: all, count: 4).isEmpty)
    let again = picker.pick(for: 2, have: all, count: 4)
    #expect(again == [BlockRequest(piece: 0, offset: 32_768, length: 16_384)])
    guard case .accepted(_, let whole?) = picker.receive(again[0], Data(repeating: 9, count: 16_384), from: 2) else { throw CancellationError() }
    #expect(whole.parts.map(\.first) == [0, 1, 9, 3] && whole.suppliers == [1, 1, 2, 1])
    picker.pieceVerified(0)
    #expect(picker.isComplete && picker.bufferedBytes == 0)
}

@Test func aHybridKnowsBothItsHashes() throws {
    let fixture = TorrentFixture.version2("t", [.init(["t"], size: 9)], .hybrid)
    let state = try Metainfo(torrentFile: fixture.metainfo).state()
    let hash = try #require(InfoHash(state))
    #expect(hash.v1?.bytes == fixture.infoHash && hash.v2 == fixture.infoHashV2 && hash.magnet == "magnet:?xt=urn:btih:\(fixture.infoHashHex)")
    #expect(hash.covers(InfoHash(v1: hash.v1!)) && hash.covers(InfoHash(v2: hash.v2!)!) && !InfoHash(v1: hash.v1!).covers(hash) && hash.overlaps(InfoHash(v2: hash.v2!)!))
    #expect(InfoHash(v2: hash.v2!)!.magnet == "magnet:?xt=urn:btmh:1220\(fixture.infoHashV2Hex)")
    // The checksums that SHA-1 accepts and the tree does not, and the other way round.
    let parsed = try Metainfo(torrentFile: TorrentFixture.version2("t", [.init(["t"], size: 9)], .hybrid, pieces: Data(count: 20)).metainfo)
    let verifier = MerklePieceVerifier(parsed, parsed.v2!, parsed.version2Map!, PieceGeometry(parsed))
    #expect(verifier.check(piece: 0, [fixture.data(offset: 0, length: 9)]) == .disagreement)
    #expect(verifier.check(piece: 0, [Data(count: 9)]) == .wrong(leaves: [Hash32(sha256: Data(count: 9))]))
}
