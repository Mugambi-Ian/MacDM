import CryptoKit
import Foundation
import MacDMTestSupport
import Testing

// Checks the shared test support itself.

private func hex(_ data: Data) -> String { SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined() }

@Test func rangeServerContentMatchesSwift() async throws {
    let server = try await RangeServer.start()
    let size: Int64 = 1_000_003
    let content = RangeContent(seed: 42, size: size)
    let (whole, _) = try await URLSession.shared.data(from: server.url("a b.bin", size: size, seed: 42))
    #expect(hex(whole) == content.sha256)
    #expect(whole == content.data(0..<size))

    let hash = server.baseURL.appending(path: "hash/x").appending(queryItems: [.init(name: "size", value: "\(size)"), .init(name: "seed", value: "42")])
    #expect(String(decoding: try await URLSession.shared.data(from: hash).0, as: UTF8.self) == content.sha256)

    var request = URLRequest(url: server.url("a b.bin", size: size, seed: 42))
    request.setValue("bytes=65530-200000", forHTTPHeaderField: "Range")
    let (part, _) = try await URLSession.shared.data(for: request)
    #expect(part == content.data(65530..<200_001))
    let last = try #require(try server.requests().last)
    #expect(last.range == "bytes=65530-200000" && last.status == 206 && last.first == 65530 && last.last == 200_000)

    try Data("hello".utf8).write(to: server.staticDirectory.appending(path: "x.txt"))
    #expect(try await URLSession.shared.data(from: server.staticURL("x.txt")).0 == Data("hello".utf8))

    server.stop()
    await #expect(throws: URLError.self) { try await URLSession.shared.data(from: server.staticURL("x.txt")) }
}

@Test func manualClockWakesInOrder() async throws {
    let clock = ManualClock()
    let log = MemoryJobStore()
    let ticker = Task {
        for second in 1...3 {
            try await clock.sleep(for: .seconds(1))
            await log.upsert(.init(name: "\(second) at \(clock.now.offset)", sources: [], destinationDirectory: ""))
        }
    }
    while clock.sleeperCount == 0 { await Task.yield() }
    await clock.advance(by: .milliseconds(999))
    #expect(await log.jobs.isEmpty)
    await clock.advance(by: .milliseconds(1))
    while await log.jobs.count < 1 || clock.sleeperCount == 0 { await Task.yield() }
    #expect(await log.jobs.map(\.name) == ["1 at 1.0 seconds"])

    ticker.cancel()
    await #expect(throws: CancellationError.self) { try await ticker.value }
    #expect(clock.sleeperCount == 0)
}

@Test func loopbackGuardStopsOtherHosts() async throws {
    let configuration = URLSessionConfiguration.ephemeral
    let log = LoopbackGuard.install(in: configuration)
    let other = LoopbackGuard.install(in: URLSessionConfiguration.ephemeral)
    let session = URLSession(configuration: configuration)
    await #expect(throws: URLError.self) { try await session.data(from: URL(string: "http://guard-test.invalid/")!) }
    #expect(log.violations == ["guard-test.invalid"])
    #expect(other.violations.isEmpty)
    let server = try await RangeServer.start()
    #expect(try await session.data(from: server.url("x", size: 10)).0.count == 10)
}

@Test func stoppingTheServerReturnsFromAsyncCode() async throws {
    for _ in 0..<5 {
        let server = try await RangeServer.start()
        server.stop()
        server.stop()
        await #expect(throws: (any Error).self) { try await URLSession(configuration: .ephemeral).data(from: server.baseURL) }
    }
}
