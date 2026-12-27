import Foundation
import MacDMModels
import MacDMTestSupport
import Testing
@testable import MacDMSearch

@Test func aNewSearchCancelsTheOneInFlight() async throws {
    let server = try await ScriptedSource.start { $0.query["q"] == "first" ? .hang : .text(rss([item("Second")])) }
    let fixture = Fixture()
    let sources = [try fixture.source("A", server.baseURL)]
    let first = await fixture.client.search("first", sources: sources)
    while server.requests.isEmpty { try await Task.sleep(for: .milliseconds(5)) }
    let second = await fixture.search("second", sources)
    var reports: [SearchReport] = []
    for await report in first { reports.append(report) }
    #expect(reports.isEmpty)
    #expect(second.results.map(\.title) == ["Second"])
}

@Test func payloadIsTheMagnetElseTheTorrentFile() async throws {
    let torrent = Data("d4:infod4:name4:madeee".utf8)
    let other = try await ScriptedSource.start { _ in .text("unused") }
    let server = try await ScriptedSource.start { request in
        switch request.path {
        case "/file": ScriptedSource.Reply(body: torrent)
        case "/to-magnet": .redirect(to: magnetText(hashB))
        case "/page": .text("<html></html>")
        case "/away": .redirect(to: "http://localhost:\(other.port)/file")
        case "/huge": ScriptedSource.Reply(headers: ["Content-Length": "20000000", "Content-Type": "application/x-bittorrent"], body: Data("d".utf8))
        default: .text("no", status: 404)
        }
    }
    let fixture = Fixture()
    let base = server.baseURL.deletingLastPathComponent()
    func result(_ path: String, magnet: URL? = nil) -> SearchResult {
        let url = URL(string: "\(base.absoluteString)\(path)?apikey=\(secretKey)")!
        return SearchResult(id: path, title: path, magnet: magnet, torrent: SearchTorrentLink(url: url, sourceID: UUID()))
    }
    let magnet = try #require(URL(string: magnetText(hashA)))
    #expect(try await fixture.client.payload(for: result("file", magnet: magnet)) == .magnet(magnet))
    #expect(server.requests.isEmpty)
    #expect(try await fixture.client.payload(for: result("file")) == .file(torrent))
    #expect(try await fixture.client.payload(for: result("to-magnet")) == .magnet(#require(URL(string: magnetText(hashB)))))
    let failures: [(String, SearchError)] = [
        ("page", .notATorrent), ("away", .redirectRefused), ("huge", .tooLarge), ("missing", .httpStatus(404)),
    ]
    for (path, expected) in failures {
        do {
            _ = try await fixture.client.payload(for: result(path))
            Issue.record("\(path) succeeded")
        } catch {
            #expect(error == expected, "\(path)")
            #expect(!printed(error).contains(secretKey))
        }
    }
    #expect(other.requests.isEmpty)
    #expect(!printed(result("file")).contains(secretKey))
}

@Test func aTorrentAddressWithAKeyIsNotFetchedOverPublicHTTP() async throws {
    let fixture = Fixture()
    let url = try #require(URL(string: "http://files.invalid/get?apikey=\(secretKey)"))
    let result = SearchResult(id: "x", title: "x", torrent: SearchTorrentLink(url: url, sourceID: UUID()))
    await #expect(throws: SearchError.insecureAddress) { try await fixture.client.payload(for: result) }
    #expect(fixture.log.violations.isEmpty)
}

@Test func addresses() throws {
    for good in ["https://source.invalid/api", "source.invalid/api", "http://127.0.0.1:9/x", "http://localhost/",
                 "http://[::1]:8/", "http://10.1.2.3/", "http://172.16.0.1/", "http://172.31.255.255/",
                 "http://192.168.1.2:9117/", "http://169.254.0.5/", "http://[fd00::2]/", "http://[fe80::1]/"] {
        #expect(throws: Never.self, "\(good)") { try SourceAddress.parse(good) }
    }
    for bad in ["", "ftp://127.0.0.1/", "file:///etc/hosts", "https://", "https://user:pass@source.invalid/",
                "http://source.invalid/", "http://192.169.0.1/", "http://11.0.0.1/", "http://[2001:db8::1]/",
                "http://2130706433/", "http://127.1/", "http://10.0.0.1.invalid/", "http://name.local/"] {
        #expect(throws: SearchError.self, "\(bad)") { try SourceAddress.parse(bad) }
    }
    let parsed = try SourceAddress.parse(" https://source.invalid/api?apikey=\(secretKey)&extra=1&t=caps#frag ")
    #expect(parsed.url.absoluteString == "https://source.invalid/api?extra=1" && parsed.apiKey == secretKey)
}

@Test func sourceListKeepsKeysOutOfSettings() async throws {
    let settings = MemorySettingsStore()
    let secrets = MemorySecretStore()
    let list = SourceList(settings: settings, secrets: secrets)
    var source = SearchSource(displayName: "A", baseURL: URL(string: "https://one.invalid/api")!)
    try await list.save(source, key: .set(secretKey))
    #expect(list.hasKey(source.id))
    let stored = try JSONEncoder().encode(await settings.load())
    #expect(!String(decoding: stored, as: UTF8.self).contains(secretKey))
    #expect(try JSONDecoder().decode(Settings.self, from: stored).searchSources == [source])

    source.displayName = "B"
    try await list.save(source, key: .keep)
    #expect(list.hasKey(source.id))
    // A key never follows a source to another host.
    source.baseURL = URL(string: "https://two.invalid/api")!
    try await list.save(source, key: .keep)
    #expect(!list.hasKey(source.id))

    try await list.save(source, key: .set(secretKey))
    #expect(try await list.setEnabled(false, source.id).map(\.enabled) == [false])
    #expect(try await list.remove(source.id).isEmpty)
    #expect(try secrets.get(.searchAPIKey(sourceID: source.id)) == nil)

    source.baseURL = URL(string: "http://far.invalid/")!
    await #expect(throws: SearchError.insecureAddress) { try await list.save(source, key: .keep) }
}

@Test func settingsWithoutSourcesStillLoad() throws {
    #expect(try JSONDecoder().decode(Settings.self, from: Data("{}".utf8)).searchSources.isEmpty)
    let bare = "{\"searchSources\":[{\"id\":\"\(UUID().uuidString)\",\"baseURL\":\"https://one.invalid/api\"}]}"
    let source = try #require(try JSONDecoder().decode(Settings.self, from: Data(bare.utf8)).searchSources.first)
    #expect(source.enabled && source.displayName.isEmpty && SourceRef(source).name == "one.invalid")
    let key = SecretKey.searchAPIKey(sourceID: source.id)
    #expect(SecretKey(account: key.account) == key)
}

/// The module writes no log at all, so no log line can hold a key or a query.
@Test func theModuleHasNoLogging() throws {
    let sources = URL(filePath: #filePath).deletingLastPathComponent().appending(path: "../../Sources/MacDMSearch").standardized
    let files = try FileManager.default.contentsOfDirectory(at: sources, includingPropertiesForKeys: nil)
    #expect(!files.isEmpty)
    for file in files {
        let text = try String(contentsOf: file, encoding: .utf8)
        for call in ["print(", "NSLog", "os_log", "Logger(", "import os", "debugPrint", "fputs"] {
            #expect(!text.contains(call), "\(file.lastPathComponent) uses \(call)")
        }
    }
}
