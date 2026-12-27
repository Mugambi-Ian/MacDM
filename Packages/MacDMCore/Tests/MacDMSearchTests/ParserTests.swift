import Foundation
import MacDMModels
import Testing
@testable import MacDMSearch

private let source = SourceRef(id: UUID(), name: "A")
private let base = URL(string: "http://127.0.0.1:1/api")!

private func parse(_ text: String) throws -> [SearchResult] {
    try ResultParser.results(Data(text.utf8), baseURL: base, source: source)
}

@Test func torrentFilesNearerThanTheSourceAreLeftOut() throws {
    let text = Data(rss([item("One", hash: nil, link: "http://127.0.0.1:9/a.torrent"), item("Two", link: "http://192.168.1.1/b.torrent"),
                         item("Three", hash: nil, link: "http://files.invalid/c.torrent")]).utf8)
    let far = try ResultParser.results(text, baseURL: try #require(URL(string: "https://source.invalid/api")), source: source)
    #expect(far.map(\.title) == ["Two", "Three"])
    #expect(far.first?.torrent == nil && far.first?.magnet != nil)
    #expect(try ResultParser.results(text, baseURL: base, source: source).count == 3)
}

@Test func hostileTitlesAndValues() throws {
    let long = String(repeating: "x", count: 100_000)
    let marks = "a" + String(repeating: "\u{0301}", count: 50_000)
    let results = try parse(rss([
        "<item><title>&#x202E;evil&#x200B;name\n\t two&#x7;</title><torznab:attr name=\"magneturl\" value=\"\(magnetText(hashA).replacing("&", with: "&amp;"))\"/>"
            + "<torznab:attr name=\"seeders\" value=\"-4\"/><torznab:attr name=\"leechers\" value=\"99999999999999999999\"/>"
            + "<size>-1</size><category>\(long)</category></item>",
        item(long, hash: hashB, seeders: nil, extra: "<torznab:attr name=\"peers\" value=\"abc\"/><size>9223372036854775807</size>"),
        item(marks, hash: String(repeating: "c", count: 40), seeders: 1),
        item("", hash: String(repeating: "d", count: 40), seeders: 0),
    ]))
    #expect(results.count == 4)
    let first = results[0]
    #expect(first.title == "evilname two")
    #expect(first.seeders == nil && first.leechers == nil && first.size == nil && first.category?.count == 60)
    #expect(results[1].title.count == 300 && results[1].size == nil)
    #expect(results[2].title.unicodeScalars.count <= 1_200)
    #expect(results[3].title == "Untitled")
}

@Test func linksThatAreNotTorrentsAreDropped() throws {
    let bad = [
        "magnet:?dn=nothing", "magnet:?xt=urn:btih:123", "magnet:?xt=urn:sha1:\(hashA)",
        "javascript:alert(1)", "file:///etc/passwd", "magnet:?xt=urn:btih:\(hashA)&dn=\(String(repeating: "x", count: 9_000))",
    ]
    let items = bad.map { "<item><title>t</title><torznab:attr name=\"magneturl\" value=\"\(escape($0))\"/></item>" }
        + ["<item><title>t</title><enclosure url=\"file:///etc/passwd\" type=\"application/x-bittorrent\"/></item>",
           "<item><title>t</title><enclosure url=\"http://u:p@127.0.0.1/a.torrent\" type=\"application/x-bittorrent\"/></item>",
           "<item><title>t</title><enclosure url=\"/film.mp4\" type=\"video/mp4\"/></item>"]
    #expect(try parse(rss(items)).isEmpty)
}

@Test func magnetsInTheUsualPlacesAndVersion2() throws {
    let v2 = String(repeating: "9f", count: 32)
    let results = try parse(rss([
        "<item><title>link</title><link>\(escape(magnetText(hashA)))</link></item>",
        "<item><title>enclosure</title><enclosure url=\"\(escape(magnetText(hashB)))\"/></item>",
        "<item><title>v2</title><guid>magnet:?xt=urn:btmh:1220\(v2)</guid></item>",
    ]))
    #expect(results.map(\.infoHash) == [hashA, hashB, v2])
    #expect(results.allSatisfy { $0.magnet != nil })
}

@Test func rowsAreCapped() throws {
    let items = (0..<1_500).map { "<item><title>\($0)</title><enclosure url=\"/\($0).torrent\"/></item>" }
    #expect(try parse(rss(items)).count == ResultParser.maximumItems)
}

private struct Generator: RandomNumberGenerator {
    var state: UInt64
    mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var value = state
        value = (value ^ (value >> 30)) &* 0xBF58_476D_1CE4_E5B9
        value = (value ^ (value >> 27)) &* 0x94D0_49BB_1331_11EB
        return value ^ (value >> 31)
    }
}

@Test func fuzzTheResultParser() {
    let seed = Array(rss([
        item("One", link: "/a.torrent", extra: "<size>10</size><torznab:attr name=\"infohash\" value=\"\(hashA)\"/>"),
        item("Two &amp; three", hash: hashB, seeders: 2, extra: "<pubDate>Sun, 06 Sep 2026 10:00:00 +0000</pubDate>"),
    ]).utf8)
    let pieces = ["<", ">", "\"", "&", "&#0;", "magnet:?xt=urn:btih:", "<item>", "</item>", "=", "%", "\u{202E}",
                  "-1", "99999999999999999999", "<!DOCTYPE x>", "<![CDATA[", "torznab:attr", "<error code=\""]
    var random = Generator(state: 0x5EED)
    for round in 0..<4_000 {
        var bytes = seed
        for _ in 0..<Int.random(in: 1...8, using: &random) {
            let at = Int.random(in: 0..<bytes.count, using: &random)
            switch Int.random(in: 0..<4, using: &random) {
            case 0: bytes[at] = UInt8.random(in: 0...255, using: &random)
            case 1: bytes.insert(contentsOf: pieces.randomElement(using: &random)!.utf8, at: at)
            case 2: bytes.removeSubrange(at..<min(bytes.count, at + Int.random(in: 1...60, using: &random)))
            default: bytes.insert(contentsOf: bytes[at..<min(bytes.count, at + 120)], at: at)
            }
            if bytes.isEmpty { bytes = [0] }
        }
        let data = Data(bytes)
        _ = ResultParser.errorCode(in: data)
        _ = try? ResultParser.capabilities(data)
        guard let results = try? ResultParser.results(data, baseURL: base, source: source) else { continue }
        for result in SearchResults.merge(results) {
            #expect(result.title.count <= 300, "round \(round)")
            #expect(result.magnet != nil || result.torrent != nil, "round \(round)")
            #expect((result.seeders ?? 0) >= 0 && (result.size ?? 1) > 0, "round \(round)")
        }
    }
}
