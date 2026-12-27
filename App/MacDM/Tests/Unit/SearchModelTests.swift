import Foundation
import MacDMModels
import MacDMSearch
import MacDMTestSupport
import Testing
@testable import MacDM

private let key = "kEy-SECRET-7f3a9"
private let hash = String(repeating: "a1", count: 20)

private func reply(_ items: String) -> ScriptedSource.Reply {
    .text("<?xml version=\"1.0\"?><rss version=\"2.0\" xmlns:torznab=\"http://torznab.com/schemas/2015/feed\">"
        + "<channel><title>Made up</title>\(items)</channel></rss>")
}

@MainActor private final class Added {
    var calls: [(urls: [URL], immediately: Bool)] = []
}

@MainActor private struct SearchFixture {
    let settings = MemorySettingsStore()
    let secrets = MemorySecretStore()
    let directory: TemporaryDirectory
    let added = Added()
    let model: SearchModel
    let sources: SearchSettingsModel

    init() throws {
        directory = try TemporaryDirectory()
        let log = LoopbackGuard.Log()
        let client = SearchClient(secrets: secrets, configuration: {
            let configuration = URLSessionConfiguration.ephemeral
            LoopbackGuard.install(in: configuration, log: log)
            return configuration
        })
        let added = added
        model = SearchModel(client: client, settings: settings, torrentDirectory: directory.url.appending(path: "torrents")) {
            added.calls.append(($0, $1))
        }
        sources = SearchSettingsModel(settings: settings, secrets: secrets, client: client)
    }

    func addSource(_ name: String, _ address: String) async {
        sources.presentAdd()
        guard let form = sources.editor else { return }
        form.name = name
        form.address = address
        await sources.save(form)
    }
}

@MainActor struct SearchModelTests {
    @Test func T45_noSourcesShowsTheEmptyStateAndSendsNothing() async throws {
        let fixture = try SearchFixture()
        await fixture.model.reloadSources()
        fixture.model.query = "anything"
        #expect(!fixture.model.hasSources && !fixture.model.canSearch)
        await fixture.model.search()?.value
        #expect(!fixture.model.isSearching && !fixture.model.hasSearched && fixture.model.rows.isEmpty)
    }

    @Test func rowsSortBySeedersAndDownloadGoesToTheAddFlow() async throws {
        let torrent = Data("d4:infod4:name4:madeee".utf8)
        let server = try await ScriptedSource.start { request in
            if request.path == "/one.torrent" { return ScriptedSource.Reply(body: torrent) }
            return reply("<item><title>B few</title><size>5</size><enclosure url=\"/one.torrent\" type=\"application/x-bittorrent\"/>"
                + "<torznab:attr name=\"seeders\" value=\"1\"/></item>"
                + "<item><title>A many</title><size>1</size><torznab:attr name=\"magneturl\" value=\"magnet:?xt=urn:btih:\(hash)\"/>"
                + "<torznab:attr name=\"seeders\" value=\"40\"/></item>")
        }
        let fixture = try SearchFixture()
        await fixture.addSource("Local", "\(server.baseURL.absoluteString)?apikey=\(key)")
        // The key pasted with the address went to the secret store, not to the settings.
        let source = try #require(await fixture.settings.load().searchSources.first)
        #expect(source.baseURL == server.baseURL && fixture.sources.keyed == [source.id])
        #expect(try fixture.secrets.get(.searchAPIKey(sourceID: source.id)) == key)

        await fixture.model.reloadSources()
        fixture.model.query = "made"
        await fixture.model.search()?.value
        #expect(fixture.model.rows.map(\.name) == ["A many", "B few"])
        fixture.model.sortOrder = [KeyPathComparator(\SearchRow.size, order: .reverse)]
        #expect(fixture.model.rows.map(\.name) == ["B few", "A many"])

        await fixture.model.download(Set(fixture.model.rows.map(\.id)), immediately: true).value
        let call = try #require(fixture.added.calls.first)
        #expect(call.immediately && call.urls.count == 2 && fixture.model.downloadProblem == nil)
        #expect(try Data(contentsOf: call.urls[0]) == torrent)
        #expect(call.urls[1].absoluteString == "magnet:?xt=urn:btih:\(hash)")
        #expect(!call.urls.contains { $0.absoluteString.contains(key) })
    }

    @Test func failuresNameTheSourceAndNeverTheKey() async throws {
        let server = try await ScriptedSource.start { _ in .text("<error code=\"100\" description=\"\(key)\"/>") }
        let fixture = try SearchFixture()
        await fixture.addSource("Refusing", server.baseURL.absoluteString)
        await fixture.model.reloadSources()
        fixture.model.query = "made"
        await fixture.model.search()?.value
        #expect(fixture.model.failures.map(\.source.name) == ["Refusing"])
        #expect(!fixture.model.isSearching)
        var text = ""
        dump(fixture.model.failures, to: &text)
        #expect(!text.contains(key))
    }

    @Test func testButtonAndAddressRules() async throws {
        let server = try await ScriptedSource.start { request in
            request.query["apikey"] == key
                ? .text("<caps><server title=\"Made up\"/><categories><category id=\"1\"/></categories></caps>")
                : .text("<error code=\"100\"/>")
        }
        let fixture = try SearchFixture()
        let form = SearchSourceForm(editing: nil, hasStoredKey: false)
        form.address = server.baseURL.absoluteString
        await fixture.sources.test(form)
        #expect(form.test == .failed(SearchModel.message(.keyRejected)))
        form.key = key
        await fixture.sources.test(form)
        guard case .passed = form.test else {
            Issue.record("the test did not pass: \(form.test)")
            return
        }
        form.address = "http://source.invalid/api"
        await fixture.sources.save(form)
        #expect(form.problem == SearchModel.message(.insecureAddress))
        #expect(try await fixture.settings.load().searchSources.isEmpty)
    }
}
