import Foundation
@testable import MacDMEngine
import MacDMModels
import MacDMTestSupport
import Synchronization
import Testing

/// A file to fetch into, opened for writing.
private final class Target: Sendable {
    let path: String
    let descriptor: Int32

    init(_ directory: TemporaryDirectory) {
        path = directory.url.appending(path: "target").path(percentEncoded: false)
        descriptor = open(path, O_RDWR | O_CREAT | O_EXCL, 0o600)
    }
    deinit { close(descriptor) }

    var data: Data { (try? Data(contentsOf: URL(filePath: path))) ?? Data() }
}

@Suite struct FetchSessionTests {
    private func failure(_ body: () async throws(FetchFailure) -> Void) async -> FetchFailure? {
        do throws(FetchFailure) { try await body(); return nil } catch { return error }
    }

    @Test func rangeGoesIntoTheFileAtItsOffset() async throws {
        let server = try await TestServer()
        let harness = try Harness()
        let content = RangeContent(seed: 3, size: 2 * MiB)
        let url = server.url("a.bin", size: content.size, seed: 3)
        let target = Target(harness.directory)
        let connection = await harness.engine.makeFetchSession(harness.request(url)).makeConnection()
        defer { connection.close() }
        let counted = Mutex(0)

        let reply = try await connection.write(url, range: 100_000..<900_000, to: target.descriptor, at: 5000) { count in counted.withLock { $0 += count } }
        #expect(reply.bytes == 800_000)
        #expect(reply.total == content.size)
        #expect(counted.withLock { $0 } == 800_000)
        #expect(target.data == Data(count: 5000) + content.data(100_000..<900_000))

        // The same connection serves the next range; the validator from the first reply holds.
        let next = try await connection.write(url, range: 0..<5000, ifRange: reply.validator, to: target.descriptor)
        #expect(next.bytes == 5000)
        #expect(target.data.prefix(5000) == content.data(0..<5000))
        #expect(try server.requests().map(\.range) == ["bytes=100000-899999", "bytes=0-4999"])
        harness.expectNoProblems()
    }

    @Test func wrongRangeRepliesWriteNothing() async throws {
        let server = try await TestServer()
        let harness = try Harness()
        let target = Target(harness.directory)
        let session = await harness.engine.makeFetchSession(harness.request(server.baseURL))
        let connection = session.makeConnection()
        defer { connection.close() }

        let shifted = server.url("b.bin", size: MiB, ["badrange": "1"])
        guard case .protocolViolation = await failure({ () async throws(FetchFailure) in _ = try await connection.write(shifted, range: 10..<20, to: target.descriptor) })
        else { Issue.record("a wrong Content-Range was accepted"); return }
        let whole = server.url("c.bin", size: MiB, ["full200": "1"])
        guard case .protocolViolation = await failure({ () async throws(FetchFailure) in _ = try await connection.write(whole, range: 10..<20, to: target.descriptor) })
        else { Issue.record("a 200 was accepted for a range"); return }
        #expect(await failure { () async throws(FetchFailure) in
            _ = try await connection.write(server.url("d.bin", size: MiB), range: 10..<20, ifRange: "\"other\"", to: target.descriptor)
        } == .resourceChanged)
        // A range past the end is shortened by the server.
        #expect(await failure { () async throws(FetchFailure) in
            _ = try await connection.write(server.url("e.bin", size: 15), range: 10..<20, to: target.descriptor)
        } != nil)
        #expect(target.data.isEmpty)
    }

    @Test(arguments: ["0", "1"]) func memoryCapIsKept(chunked: String) async throws {
        let server = try await TestServer()
        let harness = try Harness()
        let session = await harness.engine.makeFetchSession(harness.request(server.baseURL))
        let connection = session.makeConnection()
        defer { connection.close() }
        let url = server.url("m.bin", size: 100_000, ["chunked": chunked])

        let (reply, body) = try await connection.data(url, limit: 100_000)
        #expect(body == RangeContent(seed: 1, size: 100_000).data(0..<100_000))
        #expect(reply.bytes == 100_000)
        #expect(await failure { () async throws(FetchFailure) in _ = try await connection.data(url, limit: 99_999) } == .tooLarge)
    }

    @Test func brokenOffBodiesAreNoticed() async throws {
        let server = try await TestServer()
        let harness = try Harness()
        let session = await harness.engine.makeFetchSession(harness.request(server.baseURL))
        for chunked in ["0", "1"] {
            let connection = session.makeConnection()
            defer { connection.close() }
            let url = server.url("x\(chunked).bin", size: 200_000, ["chunked": chunked, "dropafter": "50000"])
            let failure = await failure { () async throws(FetchFailure) in _ = try await connection.data(url, limit: 1_000_000) }
            #expect(failure?.verdict == .retry, "chunked=\(chunked): \(String(describing: failure))")
        }
    }

    /// Time is what the limiter asks for and nothing else, so the figures are exact on a busy Mac too.
    @Test func limitsAreHonoured() async throws {
        let server = try await TestServer()
        let clock = SkippingClock()
        let harness = try Harness(clock: clock)
        var request = harness.request(server.baseURL)
        request.speedLimit = 1_000_000
        let session = await harness.engine.makeFetchSession(request)
        let connection = session.makeConnection()
        defer { connection.close() }
        func seconds(_ name: String, _ size: Int64) async throws -> Double {
            let started = clock.now
            _ = try await connection.data(server.url(name, size: size), limit: Int(size))
            return started.duration(to: clock.now).seconds
        }
        let own = try await seconds("own.bin", 1_500_000)
        #expect(abs(own - 1.5) < 0.01, "\(own)")
        #expect(session.takeLimiterWait())
        #expect(!session.takeLimiterWait())

        // The queue's limits replace the first one; the engine's global limit is shared.
        await harness.engine.setLimits(global: 2_000_000, perJob: [:])
        await session.refreshSpeedLimit()
        let shared = try await seconds("shared.bin", 2_500_000)
        #expect(abs(shared - 1.25) < 0.01, "\(shared)")
        await harness.engine.setLimits(global: nil, perJob: [:])
        #expect(try await seconds("free.bin", 5_000_000) == 0)
    }

    @Test func cancelEndsAFetchThatIsHeldBack() async throws {
        let server = try await TestServer()
        let harness = try Harness()
        var request = harness.request(server.baseURL)
        request.speedLimit = 10_000
        let connection = await harness.engine.makeFetchSession(request).makeConnection()
        defer { connection.close() }
        let (arrived, signal) = AsyncStream<Void>.makeStream()
        let target = Target(harness.directory)
        let task = Task { () -> FetchFailure? in
            do throws(FetchFailure) {
                _ = try await connection.write(server.url("slow.bin", size: 20 * MiB), to: target.descriptor) { _ in signal.yield() }
                return nil
            } catch { return error }
        }
        for await _ in arrived { break }
        task.cancel()
        #expect(await task.value == .stopped)
        // Nothing is written once the call has returned.
        let size = target.data.count
        #expect(size < 20 * MiB)
        #expect(await failure { () async throws(FetchFailure) in _ = try await connection.data(server.baseURL, limit: 10) } == .stopped)
        #expect(target.data.count == size)
    }

    @Test func secretsAndCookiesFollowTheUsualRules() async throws {
        let server = try await TestServer()
        let harness = try Harness()
        var request = harness.request(server.baseURL)
        request.inlineSecrets = JobSecrets(cookie: "sid=abc", authorization: JobSecrets.basic(user: "u", password: "p"))
        let session = await harness.engine.makeFetchSession(request)
        let connection = session.makeConnection()
        defer { connection.close() }
        _ = try await connection.data(server.url("k.bin", size: 10, ["cookie": "sid:abc", "auth": "basic:u:p"]), limit: 10)
        let other = await harness.engine.makeFetchSession(harness.request(URL(string: "http://example.invalid/")!)).makeConnection()
        defer { other.close() }
        #expect(await failure { () async throws(FetchFailure) in _ = try await other.data(server.url("k2.bin", size: 10, ["status": "403"]), limit: 10) }?.verdict == .expired)
        #expect(await failure { () async throws(FetchFailure) in _ = try await other.data(URL(filePath: "/etc/hosts"), limit: 10) } != nil)
        let sent = try server.requests().last?.headers
        #expect(sent?["cookie"] == nil && sent?["authorization"] == nil)
        // The loopback guard is in place here too.
        #expect(await failure { () async throws(FetchFailure) in _ = try await other.data(URL(string: "http://guard-test.invalid/")!, limit: 10) } != nil)
    }

    @Test func classification() {
        #expect(FetchFailure.http(status: 404, retryAfter: nil).verdict == .fatal)
        #expect(FetchFailure.http(status: 410, retryAfter: nil).verdict == .expired)
        #expect(FetchFailure.http(status: 502, retryAfter: nil).verdict == .retry)
        #expect(FetchFailure.http(status: 503, retryAfter: .seconds(1)).verdict == .refused(retryAfter: .seconds(1)))
        #expect(FetchFailure.transport(code: URLError.notConnectedToInternet.rawValue).verdict == .offline)
        #expect(FetchFailure.transport(code: URLError.serverCertificateUntrusted.rawValue).verdict == .fatal)
        #expect(FetchFailure.disk(errno: ENOSPC).verdict == .disk(errno: ENOSPC))
    }

    @Test func paceClimbsAndBacksOff() {
        var pace = FetchPace(policy: .adaptive(max: 16), start: 8, now: .zero)
        #expect(pace.target(at: .zero) == 8)
        // One second for the connections to gather speed, three to measure, then half as many again.
        for step in 1...17 { pace.sample(bytes: 1000, work: 1000, over: .milliseconds(250), limited: false, open: 8, now: .milliseconds(250 * step)) }
        #expect(pace.target(at: .seconds(5)) == 12)
        #expect(pace.refused(open: 12, working: 0, requestedAt: .seconds(4.5), retryAfter: nil, backOff: { _ in .seconds(1) }, now: .seconds(5)) == 10)
        #expect(pace.target(at: .seconds(5)) == 10)
        #expect(pace.notBefore == .seconds(6))
        #expect(pace.bytesPerSecond > 0)
    }
}
