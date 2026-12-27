import Foundation
@testable import MacDMEngine
import MacDMModels
import MacDMTestSupport
import Testing

/// What a redirect to another host takes along, and what is kept of the address it names.
@Suite struct RedirectSecretsTests {
    private func harness() throws -> Harness {
        try Harness(sessionFactory: SessionFactory { configuration, delegate, queue in
            LoopbackGuard.install(in: configuration)
            RemoteStandIn.install(in: configuration)
            return URLSession(configuration: configuration, delegate: delegate, delegateQueue: queue)
        })
    }

    private static let context = RequestContext(
        referer: URL(string: "https://site.test/account/page?token=1")!, headers: [HTTPHeader(name: "X-Api-Key", value: "k")])

    @Test func ownHeadersStayWithTheHostTheyWereTypedFor() async throws {
        let server = try await TestServer()
        let harness = try harness()
        let near = server.url("a.bin", size: 3 * MiB)
        var request = harness.request(RemoteStandIn.url("a.bin", ["to": near.absoluteString]))
        request.request = Self.context
        #expect(await harness.run(request).finished != nil)
        let sent = try server.requests()
        #expect(sent.count > 1)
        #expect(sent.allSatisfy { $0.headers["x-api-key"] == nil })
        #expect(sent.allSatisfy { $0.headers["referer"] == "https://site.test/" })
    }

    @Test func theFirstLinkAndMirrorsGetThem() async throws {
        let server = try await TestServer()
        let harness = try harness()
        let near = server.url("a.bin", size: 3 * MiB)
        for urls in [[near], [RemoteStandIn.url("a.bin", ["to": "http://nowhere.remote.invalid/"]), near]] {
            var request = harness.request(urls[0])
            request.sources = urls.enumerated().map { Source(url: $1, role: $0 == 0 ? .primary : .mirror) }
            request.request = Self.context
            let before = try server.requests().count
            #expect(await harness.run(request).finished != nil)
            let sent = try server.requests().dropFirst(before)
            #expect(!sent.isEmpty)
            #expect(sent.allSatisfy { $0.headers["x-api-key"] == "k" && $0.headers["referer"] == "https://site.test/account/page?token=1" })
        }
    }

    @Test func aSignInInARedirectIsUsedButNotKept() async throws {
        let server = try await TestServer()
        let harness = try harness()
        let near = server.url("a.bin", size: 3 * MiB, ["auth": "basic:u:hush"])
        let request = harness.request(RemoteStandIn.url("a.bin", ["to": near.absoluteString, "signin": "u:hush"]))
        let outcome = await harness.run(request)
        let finished = try #require(outcome.finished)
        #expect(finished.finalURL?.absoluteString == near.absoluteString)
        let saved = try #require(try harness.store.load(request.jobID))
        #expect(!String(decoding: try JSONEncoder().encode(saved), as: UTF8.self).contains("hush@"))
        #expect(!"\(outcome.events)".contains("hush@"))
    }

    @Test func norDoesItGoToTheNextHost() async throws {
        let server = try await TestServer()
        let harness = try harness()
        let last = server.url("a.bin", size: 100_000)
        let middle = RemoteStandIn.url("b", host: "b.remote.invalid", ["to": last.absoluteString]).absoluteString
        let first = RemoteStandIn.url("a", ["to": middle, "signin": "u:hush"])
        #expect(await harness.run(harness.request(first)).finished != nil)
        #expect(try server.requests().allSatisfy { $0.headers["authorization"] == nil })
    }
}
