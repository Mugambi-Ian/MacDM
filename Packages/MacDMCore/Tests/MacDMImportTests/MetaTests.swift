import Foundation
@testable import MacDMImport
import MacDMModels
import Testing

private let total: Int64 = 64 << 20
private let address = "https://files.example.com/d/archive.part01.rar?key=abc"

private func encode(_ segments: [Segment], total: Int64? = total, etag: String? = "\"tag\"",
                    lastModified: String? = HyperDMFixture.lastModified, dest: String = "/tmp/x/archive.part01.rar") -> Data {
    HyperDMFixture.meta(url: address, total: total, etag: etag, lastModified: lastModified, dest: dest, segments: segments)
}

private struct Xorshift: RandomNumberGenerator {
    var state: UInt64
    mutating func next() -> UInt64 {
        state ^= state << 13
        state ^= state >> 7
        state ^= state << 17
        return state
    }
}

@Test func I1_encodeThenParse() throws {
    let segments = HyperDMFixture.segments(total: total, count: 8, progress: 3_000_000)
    let meta = try HyperDMMeta.parse(encode(segments))
    #expect(meta == HyperDMMeta(url: address, total: total, etag: "\"tag\"", lastModified: HyperDMFixture.lastModified,
                                dest: "/tmp/x/archive.part01.rar", segments: segments))
    #expect(meta.recordedBytes == 24_000_000)
    let bare = try HyperDMMeta.parse(encode(segments, etag: nil, lastModified: nil))
    #expect(bare.etag == nil && bare.lastModified == nil)
}

@Test func I2_unsortedSegments() throws {
    let segments = HyperDMFixture.segments(total: total, count: 32, progress: 100_000)
    var random = Xorshift(state: 42)
    let shuffled = segments.shuffled(using: &random)
    #expect(shuffled != segments)
    #expect(try HyperDMMeta.parse(encode(shuffled)).segments == segments)
}

@Test func I3_truncatedAtEveryOffset() {
    let data = encode(HyperDMFixture.segments(total: total, count: 8, progress: 1000))
    for length in 0..<data.count {
        #expect(throws: HyperDMMetaError.self, "length \(length)") { try HyperDMMeta.parse(data.prefix(length)) }
    }
}

@Test func I4_randomByteFlips() {
    var random = Xorshift(state: 0x9E37_79B9_7F4A_7C15)
    let original = encode(HyperDMFixture.segments(total: total, count: 8, progress: 1000))
    var accepted = 0
    for _ in 0..<10_000 {
        var data = original
        for _ in 0..<Int.random(in: 1...8, using: &random) {
            data[Int.random(in: 0..<data.count, using: &random)] ^= UInt8.random(in: 1...255, using: &random)
        }
        do {
            let meta = try HyperDMMeta.parse(data)
            accepted += 1
            #expect(throws: Never.self) { try Segment.validate(meta.segments, total: meta.total) }
            #expect(meta.recordedBytes >= 0 && meta.recordedBytes <= meta.total)
        } catch {
            #expect(error is HyperDMMetaError)
        }
    }
    // Flips inside the strings or a cursor are not detectable, so some must get through.
    #expect(accepted > 0)
}

@Test func I4_randomGarbage() {
    var random = Xorshift(state: 7)
    for _ in 0..<5_000 {
        let data = Data((0..<Int.random(in: 0...400, using: &random)).map { _ in UInt8.random(in: 0...3, using: &random) })
        if let meta = try? HyperDMMeta.parse(data) {
            #expect(throws: Never.self) { try Segment.validate(meta.segments, total: meta.total) }
        }
    }
}

@Test func I5_trailingByte() {
    let data = encode(HyperDMFixture.segments(total: total, count: 8, progress: 1000))
    #expect(throws: HyperDMMetaError.trailingBytes) { try HyperDMMeta.parse(data + [0]) }
}

@Test(arguments: [
    ("gap", [Segment(start: 0, end: 10), Segment(start: 11, end: total)]),
    ("overlap", [Segment(start: 0, end: 10), Segment(start: 9, end: total)]),
    ("cursor past end", [Segment(start: 0, end: 10, cursor: 11), Segment(start: 10, end: total)]),
    ("cursor before start", [Segment(start: 0, end: 10), Segment(start: 10, end: total, cursor: 9)]),
    ("last end is not the total", [Segment(start: 0, end: total - 1)]),
    ("past the total", [Segment(start: 0, end: total + 1)]),
    ("does not start at 0", [Segment(start: 1, end: total)]),
    ("end before start", [Segment(start: 0, end: total), Segment(start: total, end: 5, cursor: total)]),
    ("no segments", []),
    ("above Int64.max", [Segment(start: 0, end: -1)]),
])
func I6_invalidSegments(_ name: String, _ segments: [Segment]) {
    #expect(throws: HyperDMMetaError.invalidSegments, "\(name)") { try HyperDMMeta.parse(encode(segments)) }
}

@Test func I6_otherRejections() {
    let segments = [Segment(start: 0, end: total)]
    let good = encode(segments)
    func error(_ data: Data) -> HyperDMMetaError? {
        do { _ = try HyperDMMeta.parse(data) } catch { return error as? HyperDMMetaError }
        return nil
    }
    func changing(_ offset: Int, to bytes: [UInt8]) -> Data {
        var data = good
        data.replaceSubrange(offset..<(offset + bytes.count), with: bytes)
        return data
    }
    let afterURL = 8 + address.utf8.count
    let countOffset = good.count - 24 - 8
    #expect(error(good) == nil)
    #expect(error(Data(count: (1 << 20) + 1)) == .tooLarge)
    #expect(error(changing(0, to: Array(repeating: 0xFF, count: 8))) == .badLength)
    #expect(error(changing(afterURL, to: [2])) == .badTag)
    #expect(error(changing(8, to: [0xFF])) == .badString)
    #expect(error(changing(countOffset, to: [2])) == .badSegmentTable)
    #expect(error(changing(countOffset, to: Array(repeating: 0xFF, count: 8))) == .badSegmentTable)
    #expect(error(changing(afterURL + 1, to: Array(repeating: 0xFF, count: 8))) == .invalidSegments)
    #expect(error(encode(segments, total: nil)) == .unknownTotal)
    // Fits in the file, but is above the string limit.
    #expect(error(encode(segments, dest: String(repeating: "a", count: 65_537))) == .badLength)
    #expect(error(encode(segments, dest: String(repeating: "a", count: 65_536))) == nil)
    let many = (0..<Int64(4097)).map { Segment(start: $0, end: $0 + 1) }
    #expect(error(encode(many, total: 4097)) == .badSegmentTable)
    #expect(error(encode(Array(many.dropLast()), total: 4096)) == nil)
}

@Test func I7_hash8() {
    // printf '%s' <url> | shasum -a 256
    #expect(HyperDMMeta.hash8(url: "https://example.com/file.zip") == "ade2fe55")
    #expect(HyperDMMeta.hash8(url: "abc") == "ba7816bf")
}

// MARK: Safe cursors

private struct FakeFile {
    var bytes: [UInt8]
    func safe(start: Int64, cursor: Int64) throws -> Int64 {
        try SafeCursor.find(start: start, cursor: cursor) { Array(bytes[Int($0)..<(Int($0) + $1)]) }
    }
}

@Test func safeCursorRewinds() throws {
    let mebibyte = 1 << 20
    let full = FakeFile(bytes: Array(repeating: 1, count: 4 * mebibyte))
    #expect(try full.safe(start: 0, cursor: 0) == 0)
    #expect(try full.safe(start: 0, cursor: 100) == 0)
    #expect(try full.safe(start: 5000, cursor: Int64(mebibyte)) == 5000)
    #expect(try full.safe(start: 0, cursor: Int64(2 * mebibyte + 5)) == Int64(mebibyte))
    #expect(try full.safe(start: 0, cursor: Int64(4 * mebibyte)) == Int64(3 * mebibyte))
}

/// A block that is half data and half never written must not be trusted either.
@Test(arguments: [0, 1, 4095, 4096, 30_000, 65_535, 65_536, 65_537, 200_000])
func safeCursorStopsBeforeZeros(_ missing: Int) throws {
    let mebibyte = 1 << 20
    let cursor = 3 * mebibyte
    let dataEnd = cursor - mebibyte - missing
    let file = FakeFile(bytes: Array(repeating: 1, count: dataEnd) + Array(repeating: 0, count: 4 * mebibyte - dataEnd))
    let result = try file.safe(start: 0, cursor: Int64(cursor))
    #expect(result <= dataEnd)
    #expect(result > dataEnd - 4096)
}

@Test func safeCursorGivesUpAfter64MiB() throws {
    let start: Int64 = 123
    var reads: Int64 = 0
    let result = try SafeCursor.find(start: start, cursor: 1 << 40) { _, count in
        reads += Int64(count)
        return Array(repeating: 0, count: count)
    }
    #expect(result == start)
    #expect(reads == SafeCursor.walkLimit + SafeCursor.block)
}
