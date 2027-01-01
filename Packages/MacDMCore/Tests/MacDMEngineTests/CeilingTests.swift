import Foundation
@testable import MacDMEngine
import MacDMModels
import MacDMTestSupport
import Testing

/// What a ceiling above 32 connections is worth, measured on real connections to the loopback
/// server (spec/01 section 6). The server gives each connection a fixed speed, as a host that
/// throttles connections does, and can cap them all together, as a line does.
@Suite(.serialized) struct CeilingTests {
    private static let each = 256 * 1024

    private struct Run {
        var outcome: Outcome
        var seconds: Double
        var megabytesPerSecond: Double { Double(outcome.finished?.bytes ?? 0) / seconds / 1e6 }
        /// Connections at the end of the climb: the most common count of the second half.
        var settled: Int {
            let counts = outcome.progress.suffix(outcome.progress.count / 2).map(\.connectionsTarget)
            return Dictionary(grouping: counts, by: { $0 }).max { $0.value.count < $1.value.count }?.key ?? 0
        }
    }

    private func run(_ harness: Harness, _ request: JobRequest) async -> Run {
        let start = ContinuousClock.now
        let outcome = await harness.run(request)
        return Run(outcome: outcome, seconds: (ContinuousClock.now - start).seconds)
    }

    private func refusals(_ server: TestServer) throws -> Int { try server.requests().count { $0.status == 503 } }

    /// The numbers the owner asked for: the same file from a server that gives every connection
    /// 256 KiB/s, with the usual ceiling, with 256, and with 256 on a host that is already known.
    @Test(.tags(.slow), .enabled(if: ProcessInfo.processInfo.environment["MACDM_BENCHMARK"] != nil))
    func aHigherCeilingIsFasterWhereEveryConnectionPays() async throws {
        let server = try await TestServer()
        let size = 1024 * MiB
        let hash = try await serverHash(server, size: size, seed: 31)
        func url(_ name: String) -> URL { server.url(name, size: size, seed: 31, ["throttle": "\(Self.each)"]) }

        let usual = try Harness()
        let low = await run(usual, usual.request(url("usual.bin")))
        #expect(try sha256(#require(low.outcome.finished).partPath) == hash)

        let raised = try Harness()
        let high = await run(raised, raised.request(url("raised.bin"), policy: .adaptive(max: 256)))
        #expect(try sha256(#require(high.outcome.finished).partPath) == hash)
        // The next download from that host starts where this one arrived.
        let known = await run(raised, raised.request(url("known.bin"), policy: .adaptive(max: 256)))
        #expect(try sha256(#require(known.outcome.finished).partPath) == hash)

        print("ceiling 32: \(low.seconds) s, \(low.megabytesPerSecond) MB/s, peak \(low.outcome.peakConnections) connections")
        print("ceiling 256: \(high.seconds) s, \(high.megabytesPerSecond) MB/s, peak \(high.outcome.peakConnections) connections")
        print("ceiling 256, host known: \(known.seconds) s, \(known.megabytesPerSecond) MB/s, peak \(known.outcome.peakConnections) connections")
        #expect(low.outcome.peakConnections == 32)
        #expect(high.outcome.peakConnections > 200)
        #expect(high.seconds < low.seconds / 2)
        #expect(known.seconds < low.seconds / 4)
        #expect(try refusals(server) == 0)
        usual.expectNoProblems()
        raised.expectNoProblems()
    }

    /// The line carries what 40 connections bring. With a ceiling of 256 the download is faster than
    /// with 32, and it does not keep connections that bring nothing.
    @Test(.tags(.slow)) func connectionsThatBringNothingAreNotKept() async throws {
        let server = try await TestServer()
        let content = RangeContent(seed: 32, size: 320 * MiB)
        let options = ["throttle": "\(Self.each)", "line": "\(40 * Self.each)"]

        let usual = try Harness(content: content)
        let low = await run(usual, usual.request(server.url("usual.bin", size: content.size, seed: 32, options)))
        let raised = try Harness(content: content)
        let high = await run(raised, raised.request(server.url("raised.bin", size: content.size, seed: 32, options), policy: .adaptive(max: 256)))
        #expect(try sha256(#require(high.outcome.finished).partPath) == content.sha256)

        print("line of 40: ceiling 32 \(low.seconds) s; ceiling 256 \(high.seconds) s, settled at \(high.settled), peak \(high.outcome.peakConnections)")
        #expect(high.seconds < low.seconds)
        #expect((36...56).contains(high.settled))
        #expect(high.outcome.peakConnections <= 80)
        #expect(await raised.profiles.profiles.values.first.map { (30...56).contains($0.bestConnections) } == true)
        raised.expectNoProblems()
    }

    /// The host takes 40 connections. A large step is not sent all at once, so few requests are
    /// refused, and the ceiling is what the host takes, not less.
    @Test(.tags(.slow)) func aHostThatRefusesIsAskedForLittleTooMuch() async throws {
        let server = try await TestServer()
        let content = RangeContent(seed: 33, size: 320 * MiB)
        let harness = try Harness(content: content)
        let url = server.url("limited.bin", size: content.size, seed: 33, ["throttle": "\(Self.each)", "maxconns": "40"])
        let first = await run(harness, harness.request(url, policy: .adaptive(max: 256)))
        #expect(try sha256(#require(first.outcome.finished).partPath) == content.sha256)
        let ceilings = first.outcome.warnings.compactMap { if case .connectionsRefused(_, let ceiling) = $0 { ceiling } else { nil } }
        let refused = try refusals(server)
        print("host of 40: \(first.seconds) s, ceilings \(ceilings), settled at \(first.settled), peak \(first.outcome.peakConnections), \(refused) refused")
        #expect((38...40).contains(first.settled))
        // Requests that are about to be refused count as connections until they are.
        #expect(first.outcome.peakConnections <= 49)
        #expect(refused <= 24)
        let profile = try #require(await harness.profiles.profiles.values.first)
        #expect(profile.sawRefusals)
        #expect(profile.refusedAbove.map { (38...40).contains($0) } == true)

        // The next download from that host does not ask again for what was refused.
        let second = await run(harness, harness.request(server.url("limited2.bin", size: 160 * MiB, seed: 33, ["throttle": "\(Self.each)", "maxconns": "40"]),
                                                        policy: .adaptive(max: 256)))
        #expect(second.outcome.finished != nil)
        #expect(try refusals(server) == refused)
        #expect(second.outcome.peakConnections >= 38)
        harness.expectNoProblems()
    }

    /// Two downloads from one host have together what one of them may have.
    @Test(.tags(.slow)) func downloadsShareTheirHost() async throws {
        let server = try await TestServer()
        let harness = try Harness(perHost: 24)
        let options = ["throttle": "\(Self.each)"]
        let first = harness.request(server.url("a.bin", size: 96 * MiB, seed: 35, options), policy: .fixed(32))
        let second = harness.request(server.url("b.bin", size: 48 * MiB, seed: 36, options), policy: .fixed(32))
        async let one = harness.run(first)
        try await Task.sleep(for: .seconds(3))
        #expect(await harness.engine.snapshot(first.jobID)?.connectionsActive == 24)
        async let two = harness.run(second)
        var together: [Int] = []
        for _ in 0..<12 {
            try await Task.sleep(for: .milliseconds(500))
            let counts = [await harness.engine.snapshot(first.jobID)?.connectionsActive ?? 0, await harness.engine.snapshot(second.jobID)?.connectionsActive ?? 0]
            together.append(counts[0] + counts[1])
            if together.count == 12 { #expect(counts == [12, 12]) }
        }
        #expect(together.suffix(8).allSatisfy { $0 <= 24 })
        let outcomes = await [one, two]
        #expect(outcomes.allSatisfy { $0.finished != nil })
        // The one that is left has the host to itself again.
        #expect(outcomes[0].progress.suffix(8).contains { $0.connectionsActive > 12 })
        harness.expectNoProblems()
    }
}
