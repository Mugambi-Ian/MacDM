import Foundation
import MacDMEngine
import MacDMModels
import MacDMTestSupport
import Testing
@testable import MacDMQueue

/// Stands in for a web server on the internet: answers `seed.invalid` with a redirect to the address
/// in the query, without any network.
private final class RemoteSeed: URLProtocol {
    override class func canInit(with request: URLRequest) -> Bool { request.url?.host() == "seed.invalid" }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        guard let url = request.url, let text = url.query(percentEncoded: false), let target = URL(string: text),
              let response = HTTPURLResponse(url: url, statusCode: 302, httpVersion: "HTTP/1.1", headerFields: ["Location": text])
        else { return }
        client?.urlProtocol(self, wasRedirectedTo: URLRequest(url: target), redirectResponse: response)
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}

@Suite struct WebSeedRedirectTests {
    private func seeds() -> EngineWebSeeds { EngineWebSeeds(engine: engine()) }

    private func engine() -> DownloadEngine {
        let sessions = SessionFactory { configuration, delegate, queue in
            LoopbackGuard.install(in: configuration)
            configuration.protocolClasses = [RemoteSeed.self] + (configuration.protocolClasses ?? [])
            return URLSession(configuration: configuration, delegate: delegate, delegateQueue: queue)
        }
        return DownloadEngine(environment: EngineEnvironment(
            resumeStore: MemoryResumeStore(), secrets: MemorySecretStore(), hostProfiles: MemoryHostProfileStore(),
            settings: { EngineSettings(Settings()) }, sessionFactory: sessions))
    }

    @Test func aServerOnTheInternetCannotMakeMacDMAskThisMac() async throws {
        let server = try await RangeServer.start()
        let connection = seeds().makeConnection()
        defer { connection.close() }
        let target = server.url("private.bin", size: 100_000)
        let address = try #require(URL(string: "http://seed.invalid/a.bin?\(target.absoluteString)"))
        await #expect(throws: WebSeedFailure.self) { try await connection.fetch(address, range: 0..<1000) }
        #expect(try server.requests().isEmpty)
        // The same address given directly works, so nothing else kept it from being asked.
        _ = try await connection.fetch(target, range: 0..<1000)
        #expect(try server.requests().count == 1)
    }

    @Test func aBlocklistServerCannotEither() async throws {
        let server = try await RangeServer.start()
        try Data("1.2.3.4\n".utf8).write(to: server.staticDirectory.appending(path: "list"))
        let address = try #require(URL(string: "http://seed.invalid/list?http://127.0.0.1:\(server.port)/static/list"))
        await #expect(throws: (any Error).self) { try await EngineBlocklists(engine: engine()).fetch(address, limit: 1_000) }
        #expect(try server.requests().isEmpty)
    }

    @Test(arguments: [
        "127.0.0.1", "127.1", "2130706433", "0x7f.0.0.1", "0177.0.0.1", "0127.0.0.1", "0192.0168.1.1", "0.0.0.0", "localhost", "LOCALHOST.", "a.localhost",
        "[::1]", "[::]", "[::ffff:127.0.0.1]", "[::127.0.0.1]", "[64:ff9b::7f00:1]", "10.0.0.1", "172.16.0.1", "192.168.1.1",
        "169.254.169.254", "100.64.0.1", "[fe80::1]", "[fd00::1]", "[::ffff:192.168.1.1]", "nas.local",
    ])
    func nearerPlacesAreRefused(_ host: String) throws {
        let far = try #require(URL(string: "https://seed.invalid/"))
        let near = try #require(URL(string: "http://\(host)/"))
        #expect(!EngineWebSeeds.mayRedirect(from: far, to: near))
        #expect(EngineWebSeeds.mayRedirect(from: near, to: far))
        #expect(EngineWebSeeds.mayRedirect(from: near, to: near))
    }

    @Test func theNetworkMayNotPointAtThisMacAndMirrorsMayPointAtEachOther() throws {
        func url(_ host: String) throws -> URL { try #require(URL(string: "http://\(host)/")) }
        #expect(!EngineWebSeeds.mayRedirect(from: try url("192.168.1.1"), to: try url("127.0.0.1")))
        #expect(EngineWebSeeds.mayRedirect(from: try url("mirror.invalid"), to: try url("cdn.invalid")))
        #expect(EngineWebSeeds.mayRedirect(from: try url("mirror.invalid"), to: try url("203.0.113.5")))
        #expect(EngineWebSeeds.mayRedirect(from: try url("mirror.invalid"), to: try url("[2001:db8::1]")))
    }
}
