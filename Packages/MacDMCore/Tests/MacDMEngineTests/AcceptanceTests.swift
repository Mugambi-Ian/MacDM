import Foundation
@testable import MacDMEngine
import MacDMModels
import MacDMTestSupport
import Synchronization
import Testing

/// spec/01 section 14, against the range server. Serial, because most of these measure time.
@Suite(.serialized) struct AcceptanceTests {
    private func expectComplete(_ outcome: Outcome, _ content: RangeContent, sourceLocation: SourceLocation = #_sourceLocation) throws {
        let file = try #require(outcome.finished, "\(String(describing: outcome.events.last))", sourceLocation: sourceLocation)
        #expect(file.bytes == content.size, sourceLocation: sourceLocation)
        #expect(try sha256(file.partPath) == content.sha256, sourceLocation: sourceLocation)
    }

    @Test(.tags(.slow)) func E1_adaptiveUsesMoreThanEightConnections() async throws {
        let server = try await TestServer()
        let content = RangeContent(seed: 1, size: 256 * MiB)
        let harness = try Harness()
        let outcome = await harness.run(harness.request(server.url("e1.bin", size: 256 * MiB, seed: 1, ["throttle": "\(3 * MiB)"])))
        try expectComplete(outcome, content)
        #expect(outcome.peakConnections > 8)
        #expect(outcome.probed?.isRanged == true)
        #expect(await harness.profiles.profiles.count == 1)
        // The sidecar outlives .finished.
        let state = try #require(try harness.store.load(outcome.finished!.jobID))
        #expect(state.receivedBytes == content.size)
        harness.expectNoProblems()
    }

    @Test func E2_noRangeSupport() async throws {
        let server = try await TestServer()
        let content = RangeContent(seed: 2, size: 20 * MiB + 17)
        let harness = try Harness(content: content)
        let outcome = await harness.run(harness.request(server.url("e2.bin", size: content.size, seed: 2, ["norange": "1", "throttle": "\(30 * MiB)"])))
        try expectComplete(outcome, content)
        #expect(outcome.peakConnections == 1)
        #expect(outcome.progress.allSatisfy { !$0.resumable })
        #expect(outcome.warnings == [.notResumable])
        #expect(try server.requests().fetches.count == 1)
        #expect(try harness.store.load(outcome.finished!.jobID)?.sources.first?.finalURL != nil)
        harness.expectNoProblems()
    }

    /// Pausing such a download never claims that it can continue; the next start begins again.
    @Test func E2_noRangeSupportRestartsFromZero() async throws {
        let server = try await TestServer()
        let content = RangeContent(seed: 2, size: 8 * MiB)
        let harness = try Harness(content: content)
        let request = harness.request(server.url("e2b.bin", size: content.size, seed: 2, ["norange": "1", "throttle": "\(5 * MiB)"]))
        let first = await harness.run(request, pausingAt: 0.3)
        let state = try #require(first.paused)
        #expect(state.receivedBytes == 0)
        let second = await harness.run(request, resume: state)
        try expectComplete(second, content)
        #expect(second.finished?.partPath == state.partPath)
    }

    @Test func E3_unknownLength() async throws {
        let server = try await TestServer()
        let content = RangeContent(seed: 3, size: 9 * MiB + 1)
        let harness = try Harness(content: content)
        let outcome = await harness.run(harness.request(server.url("e3.bin", size: content.size, seed: 3, ["chunked": "1"])))
        try expectComplete(outcome, content)
        #expect(outcome.probed?.total == nil)
        #expect(outcome.progress.first?.total == nil)
        #expect(try harness.store.load(outcome.finished!.jobID)?.total == content.size)
        harness.expectNoProblems()
    }

    /// A chunked body that is cut off must not pass for a complete file.
    @Test(.tags(.slow)) func E3_cutOffChunkedBodyIsNotComplete() async throws {
        let server = try await TestServer()
        let harness = try Harness()
        let request = harness.request(server.url("e3b.bin", size: 6 * MiB, seed: 3, ["chunked": "1", "dropafter": "\(3 * MiB)"]))
        let outcome = await harness.run(request)
        guard case .protocolViolation = outcome.failure else { return #expect(Bool(false), "\(String(describing: outcome.events.last))") }
        #expect(try server.requests().fetches.count == 3)
    }

    @Test func E4_pauseResumeFetchesNothingTwice() async throws {
        let server = try await TestServer()
        let content = RangeContent(seed: 4, size: 48 * MiB + 123)
        let harness = try Harness(content: content)
        let request = harness.request(server.url("e4.bin", size: content.size, seed: 4, ["throttle": "\(4 * MiB)"]))
        let first = await harness.run(request, pausingAt: 0.4)
        let state = try #require(first.paused)
        #expect(state.receivedBytes >= content.size * 2 / 5)
        #expect(state.receivedBytes < content.size)
        #expect(PartCheck.problem(state, content, untouched: true) == nil)
        #expect(try harness.store.load(request.jobID)?.segments == state.segments)

        let before = try server.requests().count
        let second = await harness.run(request, resume: state)
        try expectComplete(second, content)
        let later = try server.requests().dropFirst(before).filter { $0.range != "bytes=0-0" }
        #expect(!later.isEmpty)
        for fetch in later {
            let first = try #require(fetch.first), last = try #require(fetch.last)
            for segment in state.segments { #expect(last < segment.start || first >= segment.cursor || segment.cursor == segment.start) }
        }
        harness.expectNoProblems()
    }

    @Test(.tags(.slow)) func E5_killedProcessResumes() async throws {
        let server = try await TestServer()
        let content = RangeContent(seed: 5, size: 96 * MiB)
        let directory = try TemporaryDirectory()
        let rate = 8 * 2 * MiB
        let url = server.url("e5.bin", size: content.size, seed: 5, ["throttle": "\(2 * MiB)"])

        let tool = CommandLineTool.url
        try #require(FileManager.default.isExecutableFile(atPath: tool.path), "macdm-cli is not built")
        let get = Process()
        let output = Pipe()
        get.executableURL = tool
        get.arguments = ["get", url.absoluteString, "--out", directory.url.path(percentEncoded: false), "--connections", "8", "--json-progress"]
        get.standardOutput = output
        get.standardError = FileHandle.nullDevice
        try get.run()
        struct Line: Decodable { var received: Int64 }
        var received: Int64 = 0
        for try await line in output.fileHandleForReading.bytes.lines {
            received = try JSONDecoder().decode(Line.self, from: Data(line.utf8)).received
            if received >= content.size * 2 / 5 { break }
        }
        kill(get.processIdentifier, SIGKILL)
        get.waitByPolling()

        let sidecar = directory.url.appending(path: "e5.bin.macdmpart.json")
        let state = try MacDMJSON.decoder().decode(ResumeState.self, from: Data(contentsOf: sidecar))
        #expect(PartCheck.problem(state, content) == nil)
        #expect(state.receivedBytes > 0)
        // Two seconds between checkpoints, and a little for the checkpoint itself.
        #expect(received - state.receivedBytes < rate * 5 / 2)

        let before = try server.requests().count
        let resume = Process()
        resume.executableURL = tool
        resume.arguments = ["resume", sidecar.path(percentEncoded: false)]
        resume.standardOutput = FileHandle.nullDevice
        resume.standardError = FileHandle.nullDevice
        try resume.run()
        resume.waitByPolling()
        #expect(resume.terminationStatus == 0)
        let file = directory.url.appending(path: "e5.bin").path(percentEncoded: false)
        #expect(try sha256(file) == content.sha256)
        #expect(!FileManager.default.fileExists(atPath: sidecar.path))
        for fetch in try server.requests().dropFirst(before) where fetch.range != "bytes=0-0" {
            let first = try #require(fetch.first)
            #expect(!state.segments.contains { $0.start <= first && first < $0.cursor })
        }
    }

    @Test(.tags(.slow)) func E6_droppedConnections() async throws {
        let server = try await TestServer()
        let content = RangeContent(seed: 6, size: 64 * MiB + 9)
        let harness = try Harness(content: content)
        let outcome = await harness.run(harness.request(server.url("e6.bin", size: content.size, seed: 6, ["dropafter": "\(3 * MiB)"])))
        try expectComplete(outcome, content)
        #expect(try server.requests().fetches.count > 20)
        harness.expectNoProblems()
    }

    @Test(.tags(.slow)) func E7_serverAllowsFourConnections() async throws {
        let server = try await TestServer()
        let content = RangeContent(seed: 7, size: 80 * MiB)
        let harness = try Harness(content: content)
        let outcome = await harness.run(harness.request(server.url("e7.bin", size: content.size, seed: 7, ["maxconns": "4", "throttle": "\(3 * MiB)"])))
        try expectComplete(outcome, content)
        let ceilings = outcome.warnings.compactMap { if case .connectionsRefused(_, let ceiling) = $0 { ceiling } else { nil } }
        #expect(try #require(ceilings.last) <= 4)
        #expect(try #require(outcome.progress.last).connectionsTarget <= 4)
        #expect(outcome.progress.map(\.connectionsActive).suffix(outcome.progress.count / 2).max()! >= 3)
        let profile = try #require(await harness.profiles.profiles.values.first)
        #expect(profile.sawRefusals)
        #expect(profile.bestConnections <= 4)
        harness.expectNoProblems()
    }

    @Test func E8_etagChanges() async throws {
        let server = try await TestServer()
        let content = RangeContent(seed: 8, size: 32 * MiB)
        let harness = try Harness(content: content)
        let url = server.url("e8.bin", size: content.size, seed: 8, ["etagflip": "7", "dropafter": "\(2 * MiB)"])
        let outcome = await harness.run(harness.request(url, policy: .fixed(4)))
        #expect(outcome.failure == .resourceChanged)
        let state = try #require(outcome.failedState)
        #expect(state.receivedBytes > 0)
        #expect(PartCheck.problem(state, content, untouched: true) == nil)
        harness.expectNoProblems()
    }

    /// The file changes while the job is paused, on a server without ETags. Only the date saved with
    /// the first bytes can show it.
    @Test func E8_changeWhilePaused() async throws {
        let server = try await TestServer()
        let content = RangeContent(seed: 8, size: 16 * MiB)
        let harness = try Harness(content: content)
        let file = server.staticDirectory.appending(path: "e8.bin")
        try content.data(0..<content.size).write(to: file)
        let request = harness.request(server.staticURL("e8.bin", ["noetag": "1", "throttle": "\(MiB)"]), policy: .fixed(4))
        let state = try #require(await harness.run(request, pausingAt: 0.2).paused)
        try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSince1970: 1_000_000_000)], ofItemAtPath: file.path)
        let outcome = await harness.run(request, resume: state)
        #expect(outcome.failure == .resourceChanged)
        #expect(outcome.failedState?.segments == state.segments)
        #expect(FileManager.default.fileExists(atPath: state.partPath))
    }

    @Test func E9_fullBodyToRangeRequest() async throws {
        let server = try await TestServer()
        let content = RangeContent(seed: 9, size: 32 * MiB)
        let harness = try Harness(content: content)
        let url = server.url("e9.bin", size: content.size, seed: 9, ["full200": "1", "after": "7", "dropafter": "\(2 * MiB)"])
        let outcome = await harness.run(harness.request(url, policy: .fixed(4)))
        #expect(outcome.failure == .resourceChanged)
        #expect(try server.requests().contains { $0.status == 200 && $0.range != nil })
        #expect(PartCheck.problem(try #require(outcome.failedState), content, untouched: true) == nil)
        harness.expectNoProblems()
    }

    @Test func E10_wrongContentRange() async throws {
        let server = try await TestServer()
        let content = RangeContent(seed: 10, size: 32 * MiB)
        let harness = try Harness(content: content)
        let outcome = await harness.run(harness.request(server.url("e10.bin", size: content.size, seed: 10, ["badrange": "1", "after": "1"])))
        guard case .protocolViolation = outcome.failure else { return #expect(Bool(false), "\(String(describing: outcome.failure))") }
        let state = try #require(outcome.failedState)
        #expect(state.receivedBytes == 0)
        #expect(PartCheck.problem(state, content, untouched: true) == nil)
        harness.expectNoProblems()
    }

    @Test func E11_badMirrorIsDropped() async throws {
        let server = try await TestServer()
        let content = RangeContent(seed: 11, size: 24 * MiB)
        let harness = try Harness(content: content)
        let primary = server.url("e11.bin", size: content.size, seed: 11, ["throttle": "\(4 * MiB)"])
        let mirror = server.url("e11-mirror.bin", size: content.size, seed: 11, ["corrupt": "1"])
        let outcome = await harness.run(harness.request(primary, mirror))
        try expectComplete(outcome, content)
        #expect(outcome.warnings.contains { if case .mirrorDropped = $0 { true } else { false } })
        #expect(try server.requests().filter { $0.path.hasSuffix("e11-mirror.bin") }.count <= 3)
        #expect(try harness.store.load(outcome.finished!.jobID)?.sources.last?.isDead == true)
        harness.expectNoProblems()
    }

    @Test(.tags(.slow)) func E12_goodMirrorHelps() async throws {
        let server = try await TestServer()
        let other = try await TestServer()
        let content = RangeContent(seed: 12, size: 48 * MiB)
        let harness = try Harness(content: content)
        let primary = server.url("e12.bin", size: content.size, seed: 12, ["throttle": "\(2 * MiB)"])
        let mirror = other.url("e12.bin", size: content.size, seed: 12, ["throttle": "\(12 * MiB)"])

        let clock = ContinuousClock()
        var start = clock.now
        try expectComplete(await harness.run(harness.request(primary, policy: .fixed(4))), content)
        let alone = clock.now - start
        start = clock.now
        let outcome = await harness.run(harness.request(primary, mirror, policy: .fixed(4)))
        let together = clock.now - start
        try expectComplete(outcome, content)
        // Less than 8 MiB is not split, so a slow connection may finish its last stretch alone: 4 s here.
        #expect(together < alone * 0.9, "\(together) against \(alone)")
        let sources = try #require(outcome.progress.last).sources
        #expect(sources.count == 2)
        #expect(sources.allSatisfy { $0.bytes > 0 })
        harness.expectNoProblems()
    }

    @Test(.tags(.slow)) func E13_globalLimit() async throws {
        let server = try await TestServer()
        let content = RangeContent(seed: 13, size: 15 * MiB)
        let harness = try Harness(content: content)
        await harness.engine.setLimits(global: MiB, perJob: [:])
        let clock = ContinuousClock()
        var samples: [(at: ContinuousClock.Instant, received: Int64)] = []
        let request = harness.request(server.url("e13.bin", size: content.size, seed: 13))
        let outcome = await harness.run(request) { event in
            guard case .progress(let progress) = event else { return }
            samples.append((clock.now, progress.received))
            // The rest of the file need not be slow, and shows that lifting a limit works.
            if progress.received > 13 * MiB { await harness.engine.setLimits(global: nil, perJob: [:]) }
        }
        try expectComplete(outcome, content)
        #expect(outcome.progress.contains { $0.limiterActive })
        var rates: [Double] = []
        let began = samples[0].at + .seconds(1)
        for (index, start) in samples.enumerated() where start.at >= began && start.received < 3 * MiB {
            guard let end = samples[index...].first(where: { $0.at - start.at >= .seconds(10) }), end.received <= 13 * MiB else { continue }
            rates.append(Double(end.received - start.received) / (end.at - start.at).seconds / Double(MiB))
        }
        #expect(!rates.isEmpty)
        print("R6: \(rates.count) windows of 10 s at a limit of 1 MiB/s: \(rates.min() ?? 0) to \(rates.max() ?? 0) MiB/s")
        #expect(rates.allSatisfy { abs($0 - 1) <= 0.1 }, "\(rates)")
        harness.expectNoProblems()
    }

    /// With far less than one chunk per connection and second, the transport's idle timer fires while
    /// the engine is waiting for the limit. That is not an error.
    @Test(.tags(.slow)) func E13_perJobLimitChangesWithinHalfASecond() async throws {
        let server = try await TestServer()
        let content = RangeContent(seed: 14, size: 24 * MiB)
        var settings = EngineSettings()
        settings.readIdleTimeout = 1
        let harness = try Harness(content: content, settings: settings)
        var request = harness.request(server.url("e13b.bin", size: content.size, seed: 14))
        request.speedLimit = 100 * 1024
        let clock = ContinuousClock()
        let start = clock.now
        var lifted: ContinuousClock.Instant?
        let outcome = await harness.run(request) { event in
            guard case .progress(let progress) = event, lifted == nil, clock.now - start > .seconds(5) else { return }
            #expect(progress.received < 2 * MiB)
            lifted = clock.now
            await harness.engine.setLimits(global: nil, perJob: [:])
        }
        try expectComplete(outcome, content)
        #expect(clock.now - (try #require(lifted)) < .seconds(4))
        harness.expectNoProblems()
    }

    @Test(.tags(.slow)) func E14_expiredSignedLink() async throws {
        let server = try await TestServer()
        let content = RangeContent(seed: 14, size: 32 * MiB)
        let harness = try Harness(content: content)
        let url = server.url("e14.bin", size: content.size, seed: 14,
                             ["redirect": "signed", "ttl": "5", "throttle": "\(MiB)", "dropafter": "\(3 * MiB)"])
        let outcome = await harness.run(harness.request(url, policy: .fixed(4)))
        try expectComplete(outcome, content)
        #expect(outcome.warnings.contains { if case .linkRefreshed = $0 { true } else { false } })
        #expect(try server.requests().contains { $0.status == 403 })
        harness.expectNoProblems()
    }

    @Test func E15_volumeTooSmall() async throws {
        let image = try DiskImage(megabytes: 20)
        defer { image.detach() }
        let server = try await TestServer()
        let harness = try Harness()
        var request = harness.request(server.url("e15.bin", size: 100 * MiB, seed: 15))
        request.destinationDirectory = image.path
        let outcome = await harness.run(request)
        guard case .insufficientDiskSpace(let needed, let available) = outcome.failure else {
            return #expect(Bool(false), "\(String(describing: outcome.failure))")
        }
        #expect(needed == 100 * MiB)
        #expect(available < 20 * MiB)
        #expect(try FileManager.default.contentsOfDirectory(atPath: image.path).filter { !$0.hasPrefix(".") } == [])
        #expect(try server.requests().fetches.isEmpty)
    }

    /// Something else fills the disk during the download: pause, and continue once there is room.
    @Test(.tags(.slow)) func E15_diskFillsUpMidway() async throws {
        let image = try DiskImage(megabytes: 40)
        defer { image.detach() }
        let server = try await TestServer()
        let content = RangeContent(seed: 16, size: 24 * MiB)
        let harness = try Harness(content: content)
        var request = harness.request(server.url("e15b.bin", size: content.size, seed: 16, ["throttle": "\(MiB)"]), policy: .fixed(8))
        request.destinationDirectory = image.path
        let filler = URL(filePath: image.path).appending(path: "filler")
        var isFilled = false
        let outcome = await harness.run(request) { event in
            guard case .progress(let progress) = event, !isFilled, progress.received > 2 * MiB else { return }
            isFilled = true
            let descriptor = open(filler.path, O_WRONLY | O_CREAT, 0o644)
            let block = Data(repeating: 1, count: 65536)
            while block.withUnsafeBytes({ write(descriptor, $0.baseAddress, $0.count) }) > 0 {}
            close(descriptor)
        }
        let state = try #require(outcome.paused, "\(String(describing: outcome.events.last))")
        guard case .warning(.pausing(.diskFull)) = outcome.events.dropLast().last else {
            return #expect(Bool(false), "\(outcome.events.suffix(2))")
        }
        #expect(PartCheck.problem(state, content) == nil)
        // A completely full APFS volume may refuse even a deletion for a moment.
        for _ in 0..<40 where unlink(filler.path) != 0 {
            truncate(filler.path, 0)
            try await Task.sleep(for: .milliseconds(250))
        }
        try #require(!FileManager.default.fileExists(atPath: filler.path))
        try expectComplete(await harness.run(request, resume: state), content)
        harness.expectNoProblems()
    }

    @Test func E16_slowSegmentIsSplit() async throws {
        let server = try await TestServer()
        let content = RangeContent(seed: 16, size: 32 * MiB)
        let harness = try Harness(content: content)
        // Everything but one stretch of 24 MiB is there already.
        let id = UUID()
        let part = harness.path + "/e16.bin.macdmpart"
        try (content.data(0..<8 * MiB) + Data(count: Int(24 * MiB))).write(to: URL(filePath: part))
        let url = server.url("e16.bin", size: content.size, seed: 16, ["throttle": "\(3 * MiB)"])
        let probe = try await harness.engine.probe(harness.request(url))
        let state = ResumeState(jobID: id, partPath: part, total: content.size, etag: probe.etag, lastModified: probe.lastModified,
                                segments: [Segment(start: 0, end: 8 * MiB, cursor: 8 * MiB), Segment(start: 8 * MiB, end: 32 * MiB)])
        let clock = ContinuousClock()
        let start = clock.now
        let outcome = await harness.run(harness.request(url, id: id, policy: .fixed(8)), resume: state)
        try expectComplete(outcome, content)
        #expect(outcome.progress.map(\.segments.count).max()! > 2)
        // One connection would need 8 s.
        #expect(clock.now - start < .seconds(5))
        harness.expectNoProblems()
    }

    @Test func E17_emptyFile() async throws {
        let server = try await TestServer()
        for options in [[:], ["norange": "1"], ["chunked": "1"]] {
            let harness = try Harness()
            let outcome = await harness.run(harness.request(server.url("e17.bin", size: 0, seed: 17, options)))
            let file = try #require(outcome.finished, "\(options) \(String(describing: outcome.events.last))")
            #expect(file.bytes == 0)
            #expect(try Data(contentsOf: URL(filePath: file.partPath)).isEmpty)
            #expect(try harness.store.load(file.jobID) != nil)
        }
    }

    @Test func E18_nameFromContentDisposition() async throws {
        let server = try await TestServer()
        let harness = try Harness()
        let url = server.url("e18.bin", size: 5000, seed: 18, ["disposition": "attachment; filename=\"x.txt\"; filename*=UTF-8''..%2FR%C3%A9sum%C3%A9%3A%20%E6%97%A5%E6%9C%AC.zip"])
        let outcome = await harness.run(harness.request(url))
        #expect(outcome.probed?.fileName == "-Résumé- 日本.zip")
        let file = try #require(outcome.finished)
        #expect(file.partPath == harness.path + "/-Résumé- 日本.zip.macdmpart")
        #expect(try sha256(file.partPath) == RangeContent(seed: 18, size: 5000).sha256)
    }

    @Test(.tags(.slow)) func E20_throughput() async throws {
        let server = try await TestServer()
        let harness = try Harness()
        let clock = ContinuousClock()
        let start = clock.now
        let outcome = await harness.run(harness.request(server.url("e20.bin", size: 1024 * MiB, seed: 20), policy: .fixed(16)))
        let duration = clock.now - start
        let file = try #require(outcome.finished)
        #expect(try sha256(file.partPath) == (try await serverHash(server, size: 1024 * MiB, seed: 20)))
        print("E20: 1 GiB over 16 connections in \(duration)")
        #if !DEBUG
        #expect(duration < .seconds(5))
        #endif
    }

    /// Risk R5 (spec/12 section 9).
    @Test(.tags(.slow)) func R5_threeJobsOfThirtyTwoConnections() async throws {
        let server = try await TestServer()
        let harness = try Harness()
        let before = (files: Usage.openFiles, memory: Usage.memory)
        let requests = (0..<3).map { harness.request(server.url("r5-\($0).bin", size: 512 * MiB, seed: $0, ["throttle": "\(MiB)"]), policy: .fixed(32)) }
        var streams: [AsyncStream<JobEvent>] = []
        for request in requests { streams.append(await harness.engine.start(request, resume: nil)) }
        var peak = (files: 0, memory: 0.0, connections: 0)
        for _ in 0..<20 {
            try await Task.sleep(for: .milliseconds(200))
            var connections = 0
            for request in requests { connections += await harness.engine.snapshot(request.jobID)?.connectionsActive ?? 0 }
            peak = (max(peak.files, Usage.openFiles), max(peak.memory, Usage.memory), max(peak.connections, connections))
        }
        for request in requests { await harness.engine.cancel(request.jobID, deletePartFile: true) }
        for stream in streams { for await _ in stream {} }
        try await Task.sleep(for: .seconds(1))
        print("R5: \(peak.connections) connections: \(peak.files - before.files) more descriptors, "
            + "\(Int(peak.memory - before.memory)) MiB more memory; afterwards \(Usage.openFiles - before.files) descriptors")
        #expect(peak.connections == 96)
        #expect(peak.files - before.files < 250)
        #expect(Usage.openFiles - before.files < 20)
        #expect(try FileManager.default.contentsOfDirectory(atPath: harness.path).isEmpty)
    }
}

enum Usage {
    static var openFiles: Int { (0..<4096).count { fcntl($0, F_GETFD) != -1 } }

    /// Physical footprint in MiB, as Activity Monitor shows it.
    static var memory: Double {
        var info = task_vm_info_data_t()
        var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<natural_t>.size)
        let result = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count) }
        }
        return result == KERN_SUCCESS ? Double(info.phys_footprint) / 1_048_576 : 0
    }
}

enum CommandLineTool {
    private final class Marker {}
    /// Built next to the test bundle.
    static var url: URL { Bundle(for: Marker.self).bundleURL.deletingLastPathComponent().appending(path: "macdm-cli") }
}

/// A small APFS volume in a temporary directory; needs no privileges.
final class DiskImage {
    private let directory: TemporaryDirectory
    let path: String

    init(megabytes: Int) throws {
        directory = try TemporaryDirectory()
        let mount = directory.url.appending(path: "volume", directoryHint: .isDirectory)
        path = mount.path(percentEncoded: false).trimmingSuffix("/")
        let image = directory.url.appending(path: "small.dmg").path(percentEncoded: false)
        try Self.hdiutil("create", "-size", "\(megabytes)m", "-fs", "APFS", "-volname", "MacDMTest", image)
        try Self.hdiutil("attach", image, "-nobrowse", "-mountpoint", path)
    }

    func detach() { try? Self.hdiutil("detach", path, "-force") }

    private static func hdiutil(_ arguments: String...) throws {
        let process = Process()
        process.executableURL = URL(filePath: "/usr/bin/hdiutil")
        process.arguments = arguments
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        try process.run()
        process.waitByPolling()
        try #require(process.terminationStatus == 0, "hdiutil \(arguments[0]) failed")
    }
}

extension String {
    fileprivate func trimmingSuffix(_ suffix: String) -> String { hasSuffix(suffix) ? String(dropLast(suffix.count)) : self }
}
