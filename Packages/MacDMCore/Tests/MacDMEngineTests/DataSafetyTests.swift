import Foundation
@testable import MacDMEngine
import MacDMModels
import MacDMTestSupport
import Synchronization
import Testing

/// Real time that can jump ahead, as it does while the Mac sleeps, and that remembers its long sleeps.
private final class JumpingClock: Clock, Sendable {
    struct Instant: InstantProtocol {
        var offset: Duration
        func advanced(by duration: Duration) -> Instant { Instant(offset: offset + duration) }
        func duration(to other: Instant) -> Duration { other.offset - offset }
        static func < (a: Instant, b: Instant) -> Bool { a.offset < b.offset }
    }

    private let start = ContinuousClock.now
    private let jumped = Mutex(Duration.zero)
    private let long = Mutex<[Duration]>([])
    private let skipsLongSleeps: Bool

    init(skipsLongSleeps: Bool = false) { self.skipsLongSleeps = skipsLongSleeps }

    var now: Instant { Instant(offset: start.duration(to: .now) + jumped.withLock { $0 }) }
    var minimumResolution: Duration { .zero }
    var longSleeps: [Duration] { long.withLock { $0 } }
    func jump(by duration: Duration) { jumped.withLock { $0 += duration } }

    func sleep(until deadline: Instant, tolerance: Duration?) async throws {
        let duration = now.duration(to: deadline)
        // The engine's own rhythm is 250 ms; anything longer is a back-off.
        if duration > .milliseconds(500) {
            long.withLock { $0.append(duration) }
            if skipsLongSleeps { return }
        }
        try await ContinuousClock().sleep(for: duration)
    }
}

@Suite(.serialized) struct DataSafetyTests {
    /// Same address, same size, other content, and no validators that would tell.
    @Test func aFileChangedWithoutAnySignIsNoticedOnResume() async throws {
        let server = try await TestServer()
        let harness = try Harness()
        let content = RangeContent(seed: 1, size: 8 * MiB)
        let file = server.staticDirectory.appending(path: "a.bin")
        try content.data(0..<content.size).write(to: file)
        let request = harness.request(server.staticURL("a.bin", ["noetag": "1", "nolastmodified": "1"]))
        let state = try #require(await harness.runSlowlyAndPause(request))
        try RangeContent(seed: 2, size: content.size).data(0..<content.size).write(to: file)
        #expect(await harness.run(request, resume: state).failure == .resourceChanged)
        // Nothing was added to the saved bytes, and the right file can still be continued.
        try content.data(0..<content.size).write(to: file)
        let outcome = await harness.run(request, resume: state)
        #expect(try sha256(try #require(outcome.finished).partPath) == content.sha256)
    }

    /// The owner removes a download just after pausing it.
    @Test func removingWhilePausingLeavesNoFiles() async throws {
        let server = try await TestServer()
        for _ in 0..<5 {
            let harness = try Harness()
            let request = harness.request(server.url("a.bin", size: 20 * MiB, ["throttle": "\(MiB)"]))
            let id = request.jobID
            var isDone = false
            _ = await harness.run(request) { event in
                guard case .progress(let progress) = event, !isDone, progress.received > 0 else { return }
                isDone = true
                let pausing = Task { await harness.engine.pause(id) }
                while await harness.engine.snapshot(id) != nil, !Task.isCancelled {
                    await harness.engine.cancel(id, deletePartFile: true)
                }
                await pausing.value
            }
            #expect(try FileManager.default.contentsOfDirectory(atPath: harness.path) == [])
            #expect(try harness.store.load(id) == nil)
        }
    }

    /// Some servers answer a long range with a piece of it, which is correct HTTP and no error.
    @Test func shorterRangesThanAskedForAreNoError() async throws {
        let server = try await TestServer()
        let content = RangeContent(seed: 1, size: 2 * MiB)
        let clock = JumpingClock(skipsLongSleeps: true)
        let harness = try Harness(content: content, clock: clock)
        let request = harness.request(server.url("a.bin", size: content.size, ["maxrange": "65536"]), policy: .fixed(2))
        let outcome = await harness.run(request)
        #expect(try sha256(try #require(outcome.finished).partPath) == content.sha256)
        #expect(clock.longSleeps == [])
        harness.expectNoProblems()
    }

    /// On waking, the engine's timer can fire before the system says that the Mac is awake.
    @Test func timeAsleepIsNotAStall() async throws {
        let server = try await TestServer()
        let clock = JumpingClock()
        let harness = try Harness(clock: clock)
        let request = harness.request(server.url("a.bin", size: 32 * MiB, ["throttle": "\(MiB)"]), policy: .fixed(1))
        var ticks: Int?
        let outcome = await harness.run(request) { event in
            guard case .progress(let progress) = event else { return }
            if progress.received > 0 { server.stop() }
            if let count = ticks {
                ticks = count + 1
                if count == 4 { Task { await harness.engine.pause(request.jobID) } }
            } else if progress.received > 0, progress.connectionsActive == 0 {
                ticks = 0
                clock.jump(by: .seconds(3600))
            }
        }
        #expect(ticks != nil)
        #expect(outcome.failure == nil)
        #expect(outcome.paused != nil)
    }

    /// Without ranges every try starts over, so the bytes of each try are no progress.
    @Test(arguments: [["norange": "1"], ["chunked": "1"]]) func aServerThatAlwaysCutsOffIsGivenUp(options: [String: String]) async throws {
        let server = try await TestServer()
        let harness = try Harness(clock: JumpingClock(skipsLongSleeps: true))
        let url = server.url("a.bin", size: 4 * MiB, options.merging(["dropafter": "\(2 * MiB)"]) { a, _ in a })
        let request = harness.request(url)
        let watch = Task {
            while try server.requests().count < 30 { try await Task.sleep(for: .milliseconds(20)) }
            await harness.engine.pause(request.jobID)
        }
        let outcome = await harness.run(request)
        watch.cancel()
        let failure = try #require(outcome.failure)
        #expect(failure.message() == "The server keeps closing the connection before the file is complete.")
        #expect((3...7).contains(try server.requests().fetches.count))
    }

    @Test func whatIsKnownNotToBeAPage() {
        for name in ["a.zip", "a.part1.rar", "a.bin (2)"] { #expect(WebPage.isExcluded(contentType: nil, name: name)) }
        for name in ["a.html", "a.HTM", "get.php", "a.html (2)", "a", ""] { #expect(!WebPage.isExcluded(contentType: nil, name: name)) }
        // Some servers call everything HTML.
        #expect(!WebPage.isExcluded(contentType: "text/html; charset=utf-8", name: "a.zip"))
        #expect(WebPage.isExcluded(contentType: "application/zip", name: "get.php"))
    }

    /// The owner's session at the website has ended: every link now leads to its sign-in page.
    @Test func aSignInPageIsNoChangedFile() async throws {
        let server = try await TestServer()
        let content = RangeContent(seed: 1, size: 8 * MiB)
        let harness = try Harness(content: content)
        var request = harness.request(server.url("a.bin", size: content.size))
        request.name = "a.bin"
        let state = try #require(await harness.runSlowlyAndPause(request))
        // On resume.
        request.sources = [Source(url: server.url("b.bin", size: content.size, ["loginafter": "0"]))]
        var outcome = await harness.run(request, resume: state)
        #expect(outcome.failure == .linkExpired(host: "127.0.0.1"))
        #expect(outcome.failedState?.segments == state.segments)
        // A page that belongs there is a changed file.
        var page = harness.request(server.url("a.html", size: content.size))
        let half = try #require(await harness.runSlowlyAndPause(page))
        page.sources = [Source(url: server.url("b.html", size: 100))]
        outcome = await harness.run(page, resume: half)
        #expect(outcome.failure == .resourceChanged)
        #expect(outcome.events.contains { if case .probed(let probe) = $0 { probe.contentType?.hasPrefix("text/html") == true } else { false } })
        #expect(await harness.run({ var other = request; other.sources = [Source(url: server.url("c.bin", size: 100))]; return other }(),
                                  resume: state).failure == .resourceChanged)

        // In the middle.
        request.jobID = UUID()
        request.sources = [Source(url: server.url("d.bin", size: content.size, ["loginafter": "3", "dropafter": "\(MiB)", "throttle": "\(4 * MiB)"]))]
        request.connectionPolicy = .fixed(1)
        outcome = await harness.run(request)
        #expect(outcome.failure == .linkExpired(host: "127.0.0.1"))
        // What was fetched before the page appeared is kept. The server sends slowly: bytes that arrive in
        // the same instant as the end of a cut-off response are not handed on by URLSession.
        // On failure, say what the server was asked.
        let asked = (try? server.requests().filter { $0.path.hasSuffix("d.bin") }.map { "\($0.method) \($0.range ?? "-")" }) ?? []
        #expect(try #require(outcome.failedState).receivedBytes > 0, "requests: \(asked)")

        // At the start, when the browser has said how large the file is.
        request.jobID = UUID()
        request.expectedTotal = content.size
        request.sources = [Source(url: server.url("e.bin", size: content.size, ["loginafter": "0"]))]
        #expect(await harness.run(request).failure == .linkExpired(host: "127.0.0.1"))
        harness.expectNoProblems()
    }

    /// The server asks for more patience than the stall timeout allows.
    @Test(arguments: [2, 1000]) func aWaitTheServerAskedForIsNoStall(refusals: Int) async throws {
        let server = try await TestServer()
        let clock = JumpingClock()
        var settings = EngineSettings()
        settings.stallTimeout = 30
        let harness = try Harness(settings: settings, clock: clock)
        let url = server.url("a.bin", size: MiB, ["after": "1", "failfirst": "\(refusals)", "failstatus": "503", "retryafter": "60"])
        let outcome = await harness.run(harness.request(url, policy: .fixed(1))) { event in
            // Less than what counts as sleep.
            if case .progress(let progress) = event, progress.connectionsActive == 0 { clock.jump(by: .seconds(5)) }
        }
        if refusals == 2 {
            #expect(outcome.finished != nil, "\(String(describing: outcome.failure))")
        } else {
            // Not for ever either.
            #expect(outcome.failure == .stalled)
            #expect((3...10).contains(try server.requests().fetches.count))
        }
    }

    /// Losing the network, a source, or the disk must not overrule what the owner asked for.
    @Test func theFirstEndingStands() {
        for first in [Ending.cancelled(deletePartFile: true), .paused, .finished] {
            var ending: Ending? = first
            ending.settle(.failed(.stalled))
            #expect(ending == first)
        }
        var ending: Ending?
        ending.settle(.paused)
        #expect(ending == .paused)
    }

    /// The bytes that are saved are those of the file, however they travel.
    @Test(arguments: ["a.tar", "a.tar.gz", "a.tgz", "a"], [true, false]) func aCompressedReplyGivesTheFileItself(name: String, isChunked: Bool) async throws {
        let server = try await TestServer()
        let harness = try Harness()
        let plain = RangeContent(seed: 1, size: 3 * MiB).data(0..<3 * MiB)
        let raw = server.staticDirectory.appending(path: "a.tar")
        try plain.write(to: raw)
        let gzip = Process()
        gzip.executableURL = URL(filePath: "/usr/bin/gzip")
        gzip.arguments = ["-k", raw.path(percentEncoded: false)]
        try gzip.run()
        try #require(try await gzip.exited())
        // Some servers call the compression of the file itself an encoding.
        let isArchive = name != "a.tar"
        if isArchive, name != "a.tar.gz" {
            try FileManager.default.moveItem(at: server.staticDirectory.appending(path: "a.tar.gz"), to: server.staticDirectory.appending(path: name))
        }
        var options = ["gzip": isArchive ? "label" : "1"]
        if name == "a" { options["disposition"] = "attachment; filename=a.tar.gz" }
        if isChunked { options["chunked"] = "1" }
        let outcome = await harness.run(harness.request(server.staticURL(name, options), policy: .fixed(4)))
        let done = try #require(outcome.finished, "\(String(describing: outcome.failure))")
        let saved = try Data(contentsOf: URL(filePath: done.partPath))
        let file = try Data(contentsOf: server.staticDirectory.appending(path: name))
        // Not inside the expectation, which would look for the differences between millions of bytes.
        let isSame = saved == file
        #expect(isSame, "\(saved.count) bytes, the file has \(file.count)")
        #expect(done.bytes == Int64(saved.count))
        #expect(outcome.progress.allSatisfy { $0.total == nil || $0.total == done.bytes })
        #expect(try server.requests().allSatisfy { $0.headers["accept-encoding"] == "identity" })
    }

    /// Half of a compressed reply is not the file, whatever could be made of it.
    @Test(arguments: [true, false]) func aCompressedReplyCutOffIsNotComplete(isChunked: Bool) async throws {
        let server = try await TestServer()
        let harness = try Harness(clock: JumpingClock(skipsLongSleeps: true))
        var options = ["gzip": "1", "dropafter": "\(MiB)"]
        if isChunked { options["chunked"] = "1" }
        let outcome = await harness.run(harness.request(server.url("a.bin", size: 3 * MiB, options)))
        #expect(outcome.finished == nil)
        #expect(outcome.failure == .protocolViolation(EngineError.brokenOff))
    }
}
