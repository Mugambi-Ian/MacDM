import Foundation
@testable import MacDMEngine
import MacDMModels
import MacDMTestSupport
import Testing

/// Jobs that a feed added must not be sent on to the owner's network or this Mac.
@Suite struct NearerNetworkTests {
    private func harness() throws -> Harness {
        try Harness(sessionFactory: SessionFactory { configuration, delegate, queue in
            LoopbackGuard.install(in: configuration)
            RemoteStandIn.install(in: configuration)
            return URLSession(configuration: configuration, delegate: delegate, delegateQueue: queue)
        })
    }

    private func request(_ url: URL, _ origin: JobOrigin, in harness: Harness) -> JobRequest {
        JobRequest(job: Job(name: "a.bin", sources: [Source(url: url)], destinationDirectory: harness.path, origin: origin))
    }

    private static let feed = JobOrigin.feed(id: UUID(), itemGUID: "g")

    @Test func aFeedsDownloadIsNotSentOnToThisMac() async throws {
        let server = try await TestServer()
        let harness = try harness()
        let near = server.url("private.bin", size: 100_000)
        let far = RemoteStandIn.url("a.bin", ["to": near.absoluteString])
        let outcome = await harness.run(request(far, Self.feed, in: harness))
        #expect(outcome.failure != nil)
        #expect(try server.requests().isEmpty)

        // What the owner adds may lead there, and so may a feed that is on this Mac itself.
        #expect(await harness.run(request(far, .manual, in: harness)).finished != nil)
        #expect(await harness.run(request(near, Self.feed, in: harness)).finished != nil)
    }

    @Test func norAreItsParts() async throws {
        let server = try await TestServer()
        let harness = try harness()
        let far = RemoteStandIn.url("a.bin", ["size": "100000", "to": server.url("private.bin", size: 100_000).absoluteString])
        let outcome = await harness.run(request(far, Self.feed, in: harness))
        #expect(outcome.probed != nil && outcome.failure != nil)
        #expect(try server.requests().isEmpty)
    }

    /// The addresses in a playlist are chosen by the same stranger.
    @Test func norAreFetchesOnBehalfOfTheJob() async throws {
        let server = try await TestServer()
        let harness = try harness()
        let near = server.url("private.bin", size: 100)
        let far = RemoteStandIn.url("list.m3u8", ["body": "x"])
        let connection = await harness.engine.makeFetchSession(request(far, Self.feed, in: harness)).makeConnection()
        defer { connection.close() }
        #expect(try await connection.data(far, limit: 10).body == Data("x".utf8))
        for url in [near, RemoteStandIn.url("b", ["to": near.absoluteString])] {
            do throws(FetchFailure) {
                _ = try await connection.data(url, limit: 1000)
                Issue.record("\(url) was fetched")
            } catch { #expect(error.verdict == .fatal) }
        }
        #expect(try server.requests().isEmpty)
    }
}
