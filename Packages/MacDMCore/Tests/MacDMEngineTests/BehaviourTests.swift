import Foundation
@testable import MacDMEngine
import MacDMModels
import MacDMTestSupport
import Synchronization
import Testing

/// What the acceptance table does not name.
@Suite(.serialized) struct BehaviourTests {
    private func isComplete(_ outcome: Outcome, _ content: RangeContent) throws -> Bool {
        guard let file = outcome.finished else { return false }
        return try sha256(file.partPath) == content.sha256
    }

    // MARK: Control

    @Test func secondStartIsRefusedAndSnapshotWorks() async throws {
        let server = try await TestServer()
        let harness = try Harness()
        let request = harness.request(server.url("a.bin", size: 20 * MiB, ["throttle": "\(MiB)"]))
        #expect(await harness.engine.snapshot(request.jobID) == nil)
        var second: Outcome?
        let first = await harness.run(request) { event in
            guard case .progress = event, second == nil else { return }
            second = await harness.run(request)
            #expect(await harness.engine.snapshot(request.jobID)?.total == 20 * MiB)
            Task { await harness.engine.cancel(request.jobID, deletePartFile: true) }
        }
        #expect(second?.failure == .jobAlreadyRunning)
        // A cancelled job just ends.
        #expect(first.finished == nil && first.failure == nil && first.paused == nil)
        #expect(try FileManager.default.contentsOfDirectory(atPath: harness.path) == [])
        #expect(try harness.store.load(request.jobID) == nil)
    }

    @Test func pauseDuringProbe() async throws {
        let server = try await TestServer()
        let harness = try Harness()
        let request = harness.request(server.url("a.bin", size: MiB, ["status": "503"]))
        let stream = await harness.engine.start(request, resume: nil)
        try await Task.sleep(for: .milliseconds(300))
        await harness.engine.pause(request.jobID)
        var last: JobEvent?
        for await event in stream { last = event }
        guard case .paused(let state) = last else { return #expect(Bool(false), "\(String(describing: last))") }
        #expect(state.receivedBytes == 0)
        #expect(try FileManager.default.contentsOfDirectory(atPath: harness.path) == [])
        // Such a state is no obstacle to the next start.
        var good = request
        good.sources = [Source(url: server.url("a.bin", size: MiB))]
        #expect(try isComplete(await harness.run(good, resume: state), RangeContent(seed: 1, size: MiB)))
    }

    @Test func startCanFollowPausedAtOnce() async throws {
        let server = try await TestServer()
        let content = RangeContent(seed: 1, size: 8 * MiB)
        let harness = try Harness(content: content)
        let request = harness.request(server.url("a.bin", size: content.size, ["throttle": "\(2 * MiB)"]))
        var state: ResumeState?
        for _ in 0..<3 {
            let outcome = await harness.run(request, resume: state) { event in
                if case .progress = event { Task { await harness.engine.pause(request.jobID) } }
            }
            state = outcome.paused ?? state
        }
        // Without a state the engine finds the saved one itself.
        #expect(try isComplete(await harness.run(request), content))
        #expect(try FileManager.default.contentsOfDirectory(atPath: harness.path) == ["a.bin.macdmpart"])
        harness.expectNoProblems()
    }

    @Test func completeSidecarNeedsNoServer() async throws {
        let server = try await TestServer()
        let content = RangeContent(seed: 1, size: 5 * MiB)
        let harness = try Harness()
        let request = harness.request(server.url("a.bin", size: content.size))
        #expect(try isComplete(await harness.run(request), content))
        server.stop()
        let again = await harness.run(request)
        #expect(try isComplete(again, content))
        #expect(again.finished?.finalURL == request.sources[0].url)
    }

    @Test func checkpointAllSavesWithoutStopping() async throws {
        let server = try await TestServer()
        let content = RangeContent(seed: 1, size: 8 * MiB)
        let harness = try Harness(content: content)
        let request = harness.request(server.url("a.bin", size: content.size, ["throttle": "\(MiB)"]))
        var isDone = false
        let outcome = await harness.run(request) { event in
            guard case .progress(let progress) = event, !isDone, progress.received > MiB else { return }
            isDone = true
            await harness.engine.checkpointAll()
            await harness.engine.resetStallTimers()
            #expect(try! harness.store.load(request.jobID)!.receivedBytes >= progress.received)
        }
        #expect(isDone)
        #expect(try isComplete(outcome, content))
        harness.expectNoProblems()
    }

    /// Every connection is then asleep for minutes, and has to be woken.
    @Test func pauseIsQuickUnderATightLimit() async throws {
        let server = try await TestServer()
        let content = RangeContent(seed: 1, size: 32 * MiB)
        let harness = try Harness(content: content)
        var request = harness.request(server.url("a.bin", size: content.size))
        request.speedLimit = 1000
        let id = request.jobID
        let clock = ContinuousClock()
        var asked: ContinuousClock.Instant?
        let outcome = await harness.run(request) { event in
            guard case .progress(let progress) = event, asked == nil, progress.limiterActive else { return }
            asked = clock.now
            Task { await harness.engine.pause(id) }
        }
        #expect(outcome.paused != nil)
        // Not woken, the first of them would sleep for more than a minute.
        #expect(clock.now - (try #require(asked)) < .seconds(30))
        harness.expectNoProblems()
    }

    /// What a crash can cost at most: two seconds, and what arrives while the checkpoint is made.
    @Test func progressIsSavedEveryTwoSeconds() async throws {
        let server = try await TestServer()
        let content = RangeContent(seed: 1, size: 64 * MiB)
        let clock = ManualClock()
        let harness = try Harness(content: content, clock: clock)
        let request = harness.request(server.url("a.bin", size: content.size, ["throttle": "\(MiB)"]), policy: .fixed(4))
        let id = request.jobID
        let running = Task { await harness.run(request) }
        func wait(_ condition: () async -> Bool) async throws {
            let limit = ContinuousClock.now + .seconds(120)
            while await !condition() {
                try #require(ContinuousClock.now < limit, "waited too long")
                try await Task.sleep(for: .milliseconds(5))
            }
        }
        func received() async -> Int64 { await harness.engine.snapshot(id)?.received ?? 0 }
        try await wait { await received() > 0 }
        for _ in 0..<3 {
            let (saves, before) = (harness.store.saves, await received())
            try await wait { await received() > before }
            for tick in 1...8 {
                #expect(harness.store.saves == saves, "after \(tick - 1) quarters of a second")
                try await wait { clock.sleeperCount > 0 }
                await clock.advance(by: .milliseconds(250))
            }
            try await wait { harness.store.saves > saves }
            #expect(try #require(try harness.store.load(id)).receivedBytes >= before)
        }
        await harness.engine.cancel(id, deletePartFile: true)
        _ = await running.value
        harness.expectNoProblems()
    }

    @Test func policyChangeClosesConnections() async throws {
        let server = try await TestServer()
        let content = RangeContent(seed: 1, size: 32 * MiB)
        let harness = try Harness(content: content)
        let request = harness.request(server.url("a.bin", size: content.size, ["throttle": "\(MiB)"]), policy: .fixed(16))
        var isLowered = false
        var after: [Int] = []
        let outcome = await harness.run(request) { event in
            guard case .progress(let progress) = event else { return }
            if isLowered { after.append(progress.connectionsActive) }
            if after.count == 6 { await harness.engine.setConnectionPolicy(request.jobID, .fixed(32)) }
            guard !isLowered, progress.connectionsActive == 16 else { return }
            isLowered = true
            await harness.engine.setConnectionPolicy(request.jobID, .fixed(2))
        }
        #expect(try isComplete(outcome, content))
        #expect(after.dropFirst(2).prefix(3).allSatisfy { $0 <= 2 })
        harness.expectNoProblems()
    }

    // MARK: Resume data

    @Test func damagedResumeDataIsRefusedAndKept() async throws {
        let server = try await TestServer()
        let harness = try Harness()
        let id = UUID()
        let part = harness.path + "/a.bin.macdmpart"
        try Data(count: 1000).write(to: URL(filePath: part))
        let request = harness.request(server.url("a.bin", size: 2000), id: id)
        func state(_ segments: [Segment], total: Int64 = 2000, path: String? = nil, job: UUID? = nil) -> ResumeState {
            ResumeState(jobID: job ?? id, partPath: path ?? part, total: total, segments: segments)
        }
        let bad = [
            state([Segment(start: 0, end: 2000, cursor: 10)]),
            state([Segment(start: 0, end: 900, cursor: 10), Segment(start: 901, end: 1000)], total: 1000),
            state([Segment(start: 0, end: 1000, cursor: 1001)], total: 1000),
            state([Segment(start: 0, end: 1000, cursor: 10)], total: 1000, path: "/etc/hosts"),
            state([Segment(start: 0, end: 1000, cursor: 10)], total: 1000, path: part + ".gone.macdmpart"),
            state([Segment(start: 0, end: 1000, cursor: 10)], total: 1000, job: UUID()),
        ]
        for state in bad {
            let outcome = await harness.run(request, resume: state)
            guard case .resumeDataInvalid = outcome.failure else { Issue.record("\(String(describing: outcome.events.last))"); continue }
        }
        // Right in itself, but the server has another size.
        #expect(await harness.run(request, resume: state([Segment(start: 0, end: 1000, cursor: 10)], total: 1000)).failure == .resourceChanged)
        #expect(try Data(contentsOf: URL(filePath: part)) == Data(count: 1000))
        #expect(try server.requests().fetches.isEmpty)
    }

    @Test func foreignPartFileIsLeftAlone() async throws {
        let server = try await TestServer()
        let harness = try Harness()
        let foreign = URL(filePath: harness.path + "/a.bin.macdmpart")
        try Data("mine".utf8).write(to: foreign)
        let outcome = await harness.run(harness.request(server.url("a.bin", size: 5000)))
        #expect(outcome.finished?.partPath == harness.path + "/a.bin (1).macdmpart")
        #expect(try Data(contentsOf: foreign) == Data("mine".utf8))
    }

    @Test func explicitNameWins() async throws {
        let server = try await TestServer()
        let harness = try Harness()
        var request = harness.request(server.url("a.bin", size: 5000))
        request.name = "../b/c.zip"
        request.explicitName = true
        #expect(await harness.run(request).finished?.partPath == harness.path + "/-b-c.zip.macdmpart")
    }

    // MARK: Failures

    @Test func fatalStatuses() async throws {
        let server = try await TestServer()
        let harness = try Harness()
        let cases: [(String, EngineError)] = [
            ("401", .authenticationRequired(host: "127.0.0.1")), ("403", .linkExpired(host: "127.0.0.1")), ("410", .linkExpired(host: "127.0.0.1")),
            ("404", .httpStatus(404, host: "127.0.0.1")), ("451", .httpStatus(451, host: "127.0.0.1")),
        ]
        for (status, error) in cases {
            let outcome = await harness.run(harness.request(server.url("a.bin", size: 10, ["status": status])))
            #expect(outcome.failure == error)
            #expect(outcome.failedState == nil)
        }
        #expect(await harness.run(harness.request(URL(string: "ftp://127.0.0.1/x")!)).failure == .invalidURL)
        await #expect(throws: EngineError.httpStatus(404, host: "127.0.0.1")) {
            try await harness.engine.probe(harness.request(server.url("a.bin", size: 10, ["status": "404"])))
        }
        await #expect(throws: EngineError.jobNotFound) {
            try await harness.engine.replaceSource(UUID(), old: server.baseURL, new: server.baseURL)
        }
    }

    @Test func missingAndForbiddenFolders() async throws {
        let server = try await TestServer()
        let harness = try Harness()
        var request = harness.request(server.url("a.bin", size: 10))
        request.destinationDirectory = harness.path + "/gone"
        #expect(await harness.run(request).failure == .destinationMissing(path: request.destinationDirectory))
        let locked = harness.path + "/locked"
        try FileManager.default.createDirectory(atPath: locked, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o500])
        request.destinationDirectory = locked
        #expect(await harness.run(request).failure == .permissionDenied(path: locked))
        request.destinationDirectory = "/Volumes/MacDM no such disk/x"
        let outcome = await harness.run(request)
        #expect(outcome.warnings == [.pausing(.volumeUnavailable)])
        #expect(outcome.paused != nil)
    }

    @Test func freeSpaceCheckIsInjected() async throws {
        let server = try await TestServer()
        let harness = try Harness(freeSpace: { _ in 1000 })
        #expect(await harness.run(harness.request(server.url("a.bin", size: 1001))).failure == .insufficientDiskSpace(needed: 1001, available: 1000))
        #expect(await harness.run(harness.request(server.url("a.bin", size: 1000))).finished != nil)
    }

    /// A server that dies for good: back-off, then `.stalled`. Time is the test's own.
    @Test func stallsAfterTwoMinutes() async throws {
        let server = try await TestServer()
        let content = RangeContent(seed: 1, size: 8 * MiB)
        let clock = ManualClock()
        let harness = try Harness(content: content, clock: clock)
        let request = harness.request(server.url("a.bin", size: content.size, ["dropafter": "\(MiB)"]), policy: .fixed(2))
        let ticker = Task {
            var isStopped = false
            while !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(5))
                await clock.advance(by: .milliseconds(250))
                if !isStopped, await harness.engine.snapshot(request.jobID)?.received ?? 0 >= 2 * MiB {
                    isStopped = true
                    server.stop()
                }
            }
        }
        let outcome = await harness.run(request)
        ticker.cancel()
        #expect(outcome.failure == .stalled)
        #expect(outcome.failure?.isTransient == true)
        #expect(try #require(outcome.failedState).receivedBytes >= 2 * MiB)
        #expect(clock.now.offset > .seconds(120))
        harness.expectNoProblems()
    }

    @Test func offlinePausesTheJob() async throws {
        let clock = ManualClock()
        let harness = try Harness(clock: clock, sessionFactory: SessionFactory { configuration, delegate, queue in
            configuration.protocolClasses = [OfflineProtocol.self]
            return URLSession(configuration: configuration, delegate: delegate, delegateQueue: queue)
        })
        let ticker = Task { while !Task.isCancelled { try? await Task.sleep(for: .milliseconds(5)); await clock.advance(by: .milliseconds(500)) } }
        let outcome = await harness.run(harness.request(URL(string: "http://127.0.0.1:9/x")!))
        ticker.cancel()
        #expect(outcome.warnings == [.pausing(.networkUnavailable)])
        #expect(outcome.paused != nil)
    }

    final class OfflineProtocol: URLProtocol {
        override class func canInit(with request: URLRequest) -> Bool { true }
        override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
        override func startLoading() { client?.urlProtocol(self, didFailWithError: URLError(.notConnectedToInternet)) }
        override func stopLoading() {}
    }

    // MARK: Secrets on the wire

    @Test func cookieAndAuthorizationFromTheSecretStore() async throws {
        let server = try await TestServer()
        let content = RangeContent(seed: 1, size: 4 * MiB)
        let harness = try Harness(content: content)
        var request = harness.request(server.url("a.bin", size: content.size, ["auth": "basic:me:pass:word", "cookie": "session:abc"]))
        #expect(await harness.run(request).failure == .authenticationRequired(host: "127.0.0.1"))
        try harness.secrets.setJobSecrets(JobSecrets(cookie: "session=abc", authorization: JobSecrets.basic(user: "me", password: "pass:word")), for: request.jobID)
        request.request.hasCookie = true
        request.request.hasAuthorization = true
        #expect(try isComplete(await harness.run(request), content))
        harness.expectNoProblems()
    }

    @Test func userInfoBecomesAHeader() async throws {
        let server = try await TestServer()
        let harness = try Harness()
        var parts = URLComponents(url: server.url("a.bin", size: 3000, ["auth": "basic:me:secret"]), resolvingAgainstBaseURL: false)!
        parts.user = "me"
        parts.password = "secret"
        let outcome = await harness.run(harness.request(parts.url!))
        #expect(outcome.finished != nil)
        #expect(outcome.finished?.finalURL?.user() == nil)
        #expect(try harness.store.load(outcome.finished!.jobID)?.sources.first?.originalURL.password() == nil)
    }

    // MARK: Links and mirrors

    @Test func updateLink() async throws {
        let server = try await TestServer()
        let content = RangeContent(seed: 1, size: 24 * MiB)
        let harness = try Harness(content: content)
        let old = server.url("a.bin", size: content.size, ["throttle": "\(MiB)"])
        let request = harness.request(old, policy: .fixed(4))
        // Same file, another address: no ETag to compare, so the bytes are looked at.
        let new = server.url("b.bin", size: content.size, ["noetag": "1", "nolastmodified": "1"])
        let wrongSize = server.url("c.bin", size: content.size + 1)
        let wrongTag = server.url("d.bin", size: content.size, ["etag": "other"])
        let wrongBytes = server.url("e.bin", size: content.size, ["corrupt": "1", "noetag": "1", "nolastmodified": "1"])
        var isDone = false
        let outcome = await harness.run(request) { event in
            guard case .progress(let progress) = event, !isDone, progress.received > MiB else { return }
            isDone = true
            for bad in [wrongSize, wrongTag, wrongBytes] {
                await #expect(throws: EngineError.sourceMismatch) { try await harness.engine.replaceSource(request.jobID, old: old, new: bad) }
            }
            await #expect(throws: Never.self) { try await harness.engine.replaceSource(request.jobID, old: old, new: new) }
            #expect(try! harness.store.load(request.jobID)?.sources.first?.originalURL == new)
        }
        #expect(isDone)
        #expect(try isComplete(outcome, content))
        #expect(try server.requests().contains { $0.path.hasSuffix("b.bin") && $0.range != "bytes=0-0" })
        harness.expectNoProblems()
    }

    /// The queue's way for a job that is not running: start again with another URL and the old state.
    @Test func resumeWithANewLink() async throws {
        let server = try await TestServer()
        let content = RangeContent(seed: 1, size: 12 * MiB)
        let harness = try Harness(content: content)
        var request = harness.request(server.url("a.bin", size: content.size, ["throttle": "\(MiB)"]))
        let state = try #require(await harness.run(request, pausingAt: 0.3).paused)
        request.sources = [Source(url: server.url("bad.bin", size: content.size, ["corrupt": "1", "noetag": "1", "nolastmodified": "1"]))]
        #expect(await harness.run(request, resume: state).failure == .resourceChanged)
        request.sources = [Source(url: server.url("b.bin", size: content.size, ["noetag": "1", "nolastmodified": "1"]))]
        #expect(try isComplete(await harness.run(request, resume: state), content))
        harness.expectNoProblems()
    }

    @Test func deadPrimaryWithLivingMirror() async throws {
        let server = try await TestServer()
        let content = RangeContent(seed: 1, size: 12 * MiB)
        let harness = try Harness(content: content)
        let outcome = await harness.run(harness.request(server.url("a.bin", size: content.size, ["status": "404"]), server.url("b.bin", size: content.size)))
        #expect(try isComplete(outcome, content))
        harness.expectNoProblems()
    }

    @Test func failedJobStopsAskingItsMirrors() async throws {
        let server = try await TestServer()
        // It stands still, so a mirror that asks again would wait on it for ever.
        let clock = ManualClock()
        let harness = try Harness(clock: clock, freeSpace: { _ in
            // The job fails once its mirror waits for its next try.
            for _ in 0..<12_000 where clock.sleeperCount == 0 { usleep(10_000) }
            return 10
        })
        let outcome = await harness.run(harness.request(server.url("a.bin", size: 5000), server.url("b.bin", size: 5000, ["status": "503"])))
        #expect(outcome.failure == .insufficientDiskSpace(needed: 5000, available: 10))
        #expect(try server.requests().count == 2)
        for _ in 0..<12_000 where clock.sleeperCount > 0 { try await Task.sleep(for: .milliseconds(10)) }
        #expect(clock.sleeperCount == 0)
    }

    @Test func mirrorOfAnotherSizeIsDropped() async throws {
        let server = try await TestServer()
        let content = RangeContent(seed: 1, size: 12 * MiB)
        let harness = try Harness(content: content)
        let outcome = await harness.run(harness.request(server.url("a.bin", size: content.size), server.url("b.bin", size: content.size - 1),
                                                       server.url("c.bin", size: content.size, ["norange": "1"])))
        #expect(try isComplete(outcome, content))
        harness.expectNoProblems()
    }
}
