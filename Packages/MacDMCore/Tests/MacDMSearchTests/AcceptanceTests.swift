import Foundation
import MacDMModels
import MacDMTestSupport
import Synchronization
import Testing
@testable import MacDMSearch

/// A source that wants the key, as indexer managers do.
private func keyedSource(_ items: [String]) async throws -> ScriptedSource {
    try await ScriptedSource.start { request in
        guard request.query["apikey"] == secretKey else { return .text(wrongKeyReply, status: 401) }
        return .text(request.query["t"] == "caps" ? capsReply : rss(items))
    }
}

@Test func T43_capabilitiesAndResults() async throws {
    let server = try await keyedSource([
        item("Made Up One", seeders: 7, extra: """
            <size>5000</size><pubDate>Sun, 06 Sep 2026 10:00:00 +0000</pubDate>
            <torznab:attr name="peers" value="10"/><torznab:attr name="category" value="2000"/>
            """),
        "<item><title>Only a torrent file</title><enclosure url=\"/dl/1.torrent\" length=\"99\" type=\"application/x-bittorrent\"/>"
            + "<torznab:attr name=\"infohash\" value=\"\(hashB.uppercased())\"/><torznab:attr name=\"leechers\" value=\"2\"/></item>",
        "<item><title>No link at all</title><link>http://127.0.0.1/page.html</link></item>",
    ])
    let fixture = Fixture()
    let source = try fixture.source("Alpha", server.baseURL, key: secretKey)

    let capabilities = try await fixture.client.test(source)
    #expect(capabilities == SourceCapabilities(title: "Made-up server", categoryCount: 2))

    let report = await fixture.search("made up + & =?", [source])
    #expect(report.isComplete && report.failures.isEmpty)
    #expect(report.results.map(\.title) == ["Made Up One", "Only a torrent file"])
    let first = try #require(report.results.first)
    #expect(first.size == 5000 && first.seeders == 7 && first.leechers == 3 && first.category == "2000")
    #expect(first.infoHash == hashA && first.magnet?.absoluteString == magnetText(hashA))
    #expect(first.published != nil && first.sources.map(\.name) == ["Alpha"])
    let second = report.results[1]
    #expect(second.infoHash == hashB && second.leechers == 2 && second.seeders == nil && second.size == 99)
    #expect(second.magnet == nil && second.torrent?.url.path() == "/dl/1.torrent")

    let search = try #require(server.requests.last)
    #expect(search.path == "/api" && search.query["t"] == "search" && search.query["apikey"] == secretKey)
    #expect(search.target.contains("q=made%20up%20%2B%20%26%20%3D%3F"))
    #expect(fixture.log.violations.isEmpty)
}

@Test func T43_keyRequiredAndWrong() async throws {
    let server = try await keyedSource([])
    let fixture = Fixture()
    let none = try fixture.source("No Key", server.baseURL)
    let wrong = try fixture.source("Wrong Key", server.baseURL, key: "wrong-\(secretKey)")

    await #expect(throws: SearchError.keyRejected) { try await fixture.client.test(none) }
    let report = await fixture.search("x", [none, wrong])
    #expect(report.failures.map(\.description) == [
        "No Key: the API key was not accepted", "Wrong Key: the API key was not accepted",
    ])
    #expect(!printed(report).contains(secretKey))
    #expect(!server.requests.contains { $0.query["t"] == "search" && $0.query["apikey"] == nil && $0.headers["cookie"] != nil })
}

@Test func T43_malformedOversizedAndNotASource() async throws {
    let server = try await ScriptedSource.start { request in
        switch request.path {
        case "/broken": .text("<?xml version=\"1.0\"?><rss><channel><item><title>x</item></rss>")
        case "/declared": ScriptedSource.Reply(headers: ["Content-Length": "6000000", "Content-Type": "application/rss+xml"], body: Data("<rss".utf8))
        case "/endless":
            ScriptedSource.Reply(body: Data(rss([String(repeating: "<item><title>x</title></item>", count: 250_000)]).utf8))
        case "/page": .text("<!DOCTYPE html><html><body>Sign in</body></html>")
        case "/entities": .text("<?xml version=\"1.0\"?><!DOCTYPE rss [<!ENTITY a \"aaaa\">]><rss><channel>&a;</channel></rss>")
        case "/down": .text("gone", status: 503)
        case "/limit": .text("<error code=\"500\" description=\"limit\"/>")
        default: .text("{\"json\": true}")
        }
    }
    let fixture = Fixture()
    let base = server.baseURL.deletingLastPathComponent()
    let expected: [(String, SearchError)] = [
        ("broken", .malformed), ("declared", .tooLarge), ("endless", .tooLarge), ("page", .notASource),
        ("entities", .malformed), ("down", .httpStatus(503)), ("limit", .limitReached),
    ]
    let sources = try expected.map { try fixture.source($0.0, base.appending(path: $0.0), key: secretKey) }
    let report = await fixture.search("x", sources)
    #expect(report.results.isEmpty)
    #expect(report.failures.map(\.source.name) == expected.map(\.0))
    #expect(report.failures.map(\.error) == expected.map(\.1))
    #expect(!printed(report).contains(secretKey))
    let other = try fixture.source("other", base.appending(path: "other"))
    await #expect(throws: SearchError.self) { try await fixture.client.test(other) }
}

@Test func T43_slowSourceTimesOutAfter15Seconds() async throws {
    let server = try await ScriptedSource.start { _ in .hang }
    let quick = try await ScriptedSource.start { _ in .text(rss([item("Quick")])) }
    let clock = ManualClock()
    let fixture = Fixture(clock: clock)
    let slow = try fixture.source("Slow", server.baseURL, key: secretKey)
    let stream = await fixture.client.search("x", sources: [slow, try fixture.source("Quick", quick.baseURL)])
    var reports = stream.makeAsyncIterator()

    // The quick source's results are there before the slow one is given up.
    let early = try #require(await reports.next())
    #expect(early.pending == 1 && early.results.map(\.title) == ["Quick"])

    while clock.sleeperCount < 1 || server.requests.isEmpty { try await Task.sleep(for: .milliseconds(5)) }
    await clock.advance(by: .seconds(14))
    #expect(clock.sleeperCount == 1)
    await clock.advance(by: .seconds(1))
    let last = try #require(await reports.next())
    #expect(last.isComplete && last.failures.map(\.description) == ["Slow: the source did not answer in time"])
    #expect(last.results.map(\.title) == ["Quick"])
    #expect(!printed(last).contains(secretKey))
}

@Test func T43_redirectToAnotherHostIsRefused() async throws {
    let port = Mutex(0)
    let server = try await ScriptedSource.start { request in
        switch request.path {
        // The same server by another name: following would show up in its requests.
        case "/api": .redirect(to: "http://localhost:\(port.withLock { $0 })/stolen?\(request.target.split(separator: "?")[1])")
        case "/away": .redirect(to: "https://source.invalid/api")
        case "/moved": .redirect(to: "/here?\(request.target.split(separator: "?")[1])", status: 301)
        default: .text(rss([item("Found")]))
        }
    }
    port.withLock { $0 = server.port }
    let fixture = Fixture()
    let base = server.baseURL.deletingLastPathComponent()
    let sources = try ["api", "away", "moved"].map { try fixture.source($0, base.appending(path: $0), key: secretKey) }
    let report = await fixture.search("x", sources)
    #expect(report.failures.map(\.error) == [.redirectRefused, .redirectRefused])
    #expect(report.results.map(\.sources.first?.name) == ["moved"])
    #expect(!server.requests.contains { $0.path == "/stolen" })
    #expect(fixture.log.violations.isEmpty)
    #expect(!printed(report).contains(secretKey))
}

@Test func T43_httpToAPublicHostIsRefusedBeforeAnyRequest() async throws {
    let fixture = Fixture()
    for address in ["http://source.invalid/api", "http://8.8.8.8/api", "http://172.32.0.1/api", "http://010.0.0.1/api"] {
        let source = try fixture.source("Far", #require(URL(string: address)), key: secretKey)
        await #expect(throws: SearchError.insecureAddress) { try await fixture.client.test(source) }
        let report = await fixture.search("x", [source])
        #expect(report.failures.map(\.error) == [.insecureAddress])
        #expect(!printed(report).contains(secretKey))
    }
    #expect(fixture.log.violations.isEmpty)
}

@Test func T43_keyGoesOnlyToItsOwnSourceAndIsNeverPrinted() async throws {
    let own = try await keyedSource([item("A")])
    let other = try await ScriptedSource.start { _ in .text(rss([])) }
    let fixture = Fixture()
    let sources = [try fixture.source("Own", own.baseURL, key: secretKey), try fixture.source("Other", other.baseURL)]
    let report = await fixture.search("x", sources)
    #expect(report.failures.isEmpty)
    #expect(own.requests.allSatisfy { $0.query["apikey"] == secretKey })
    #expect(!other.requests.isEmpty && !other.requests.contains { $0.target.contains("apikey") || "\($0.headers)".contains(secretKey) })

    // Nothing listens here, so the system's own error would hold the whole address.
    let closed = try await ScriptedSource.start { _ in .hang }
    let url = closed.baseURL
    closed.stop()
    let gone = try fixture.source("Gone", url, key: secretKey)
    let failed = await fixture.search("x", [gone])
    #expect(failed.failures.count == 1)
    #expect(!printed(failed).contains(secretKey))
    do {
        _ = try await fixture.client.test(gone)
        Issue.record("reached a closed port")
    } catch {
        #expect(!printed(error).contains(secretKey))
    }
}

@Test func T44_sameInfoHashFromTwoSourcesIsOneRow() async throws {
    let first = try await ScriptedSource.start { _ in
        .text(rss([item("Fewer", seeders: 3, extra: "<size>10</size>"), item("Alone", hash: hashB, seeders: 1)]))
    }
    let second = try await ScriptedSource.start { _ in
        // The same torrent, named by its base32 spelling.
        .text(rss([item("More", hash: nil, seeders: 9, extra:
            "<torznab:attr name=\"magneturl\" value=\"magnet:?xt=urn:btih:\(base32(hashA))\"/>")]))
    }
    let fixture = Fixture()
    let report = await fixture.search("x", [try fixture.source("One", first.baseURL), try fixture.source("Two", second.baseURL)])
    #expect(report.results.map(\.title) == ["More", "Alone"])
    let merged = try #require(report.results.first)
    #expect(merged.seeders == 9 && merged.size == 10 && merged.infoHash == hashA)
    #expect(merged.sources.map(\.name) == ["One", "Two"])
}

@Test func T45_noSourcesSendsNothing() async throws {
    let server = try await ScriptedSource.start { _ in .text(rss([])) }
    let fixture = Fixture()
    #expect(await fixture.search("x", []) == SearchReport())
    var off = try fixture.source("Off", server.baseURL)
    off.enabled = false
    #expect(await fixture.search("x", [off]) == SearchReport())
    #expect(await fixture.search(" \n\u{202E} ", [try fixture.source("On", server.baseURL)]) == SearchReport())
    #expect(server.requests.isEmpty && fixture.log.violations.isEmpty)
    #expect(Settings().searchSources.isEmpty)
}

private func base32(_ hex: String) -> String {
    let alphabet = Array("abcdefghijklmnopqrstuvwxyz234567")
    var bytes: [UInt8] = []
    var rest = Substring(hex)
    while !rest.isEmpty {
        bytes.append(UInt8(rest.prefix(2), radix: 16) ?? 0)
        rest = rest.dropFirst(2)
    }
    var buffer = 0, bits = 0
    var out = ""
    for byte in bytes {
        buffer = (buffer << 8 | Int(byte)) & 0xFFFF
        bits += 8
        while bits >= 5 {
            bits -= 5
            out.append(alphabet[(buffer >> bits) & 31])
        }
    }
    return out
}
