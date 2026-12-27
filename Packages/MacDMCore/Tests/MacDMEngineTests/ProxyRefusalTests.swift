import Foundation
@testable import MacDMEngine
import MacDMModels
import MacDMTestSupport
import Testing

/// With a proxy set, nothing goes around it: what the proxy does not carry fails.
@Suite struct ProxyRefusalTests {
    /// This Mac answers to the name, but macOS does not take it for an address that needs no proxy.
    private func url(_ server: TestServer) throws -> URL {
        let near = server.url("a.bin", size: 1_000)
        var parts = try #require(URLComponents(url: near, resolvingAgainstBaseURL: true))
        parts.host = "files.localhost"
        return try #require(parts.url)
    }

    private func fetch(_ url: URL, proxy: String, bypass: [String] = []) async throws -> Data? {
        var settings = EngineSettings()
        settings.proxy = proxy
        settings.proxyBypass = bypass
        let harness = try Harness(settings: settings)
        let request = JobRequest(sources: [Source(url: url)], destinationDirectory: harness.path)
        let connection = await harness.engine.makeFetchSession(request).makeConnection()
        defer { connection.close() }
        do throws(FetchFailure) { return try await connection.data(url, limit: 10_000).body } catch { return nil }
    }

    @Test(arguments: ["127.0.0.1:8080", "nonsense", "socks4://127.0.0.1:1080", "http://", "socks5://127.0.0.1:99999", "ftp://127.0.0.1"])
    func anAddressThatIsNoProxyLetsNothingThrough(_ proxy: String) async throws {
        let server = try await TestServer()
        // Reached without a proxy, even with one set, if the setting did not stop it.
        #expect(try await fetch(server.url("a.bin", size: 1_000), proxy: proxy) == nil)
        #expect(try server.requests().isEmpty)
    }

    @Test func withoutASettingTheServerIsReached() async throws {
        let server = try await TestServer()
        #expect(try await fetch(try url(server), proxy: "")?.count == 1_000)
    }

    @Test func aProxyThatAsksForAPasswordIsNotGoneAround() async throws {
        let server = try await TestServer()
        let proxy = try await TestProxy(.socks5, login: ("me", "secret"))
        #expect(try await fetch(try url(server), proxy: "socks5://me@127.0.0.1:\(proxy.port)") == nil)
        // It counts a moment after it has hung up.
        for _ in 0..<1_000 where proxy.refusals == 0 { try await Task.sleep(for: .milliseconds(10)) }
        #expect(proxy.refusals > 0 && proxy.requests.isEmpty)
        #expect(try server.requests().isEmpty)
    }

    @Test(arguments: ["socks5", "http"]) func aProxyThatIsNotThereIsNotGoneAround(_ scheme: String) async throws {
        let server = try await TestServer()
        #expect(try await fetch(try url(server), proxy: "\(scheme)://127.0.0.1:9") == nil)
        #expect(try server.requests().isEmpty)
    }

    /// The whole way: the job fails and says so.
    @Test func aDownloadFails() async throws {
        let server = try await TestServer()
        var settings = EngineSettings()
        settings.proxy = "127.0.0.1:8080"
        let harness = try Harness(settings: settings)
        let outcome = await harness.run(JobRequest(sources: [Source(url: server.url("a.bin", size: 1_000))], destinationDirectory: harness.path))
        #expect(outcome.failure != nil && outcome.finished == nil)
        #expect(try server.requests().isEmpty)
    }
}
