import Foundation
import MacDMEngine
@testable import MacDMMedia
import MacDMModels
import MacDMStore
import MacDMTestSupport
import Synchronization
import Testing

/// One at a time: many encoders at once would slow down the timing tests of other modules.
@Suite(.needsFFmpeg, .serialized) struct HLSAcceptanceTests {
    private let server: TestServer
    private let fixture: Fixture

    init() async throws {
        server = try await TestServer()
        fixture = Fixture(server: server)
    }

    private func check(_ outcome: Outcome, _ harness: Harness, kinds: [String] = ["video", "audio"], seconds: Double = Fixture.seconds,
                       sourceLocation: SourceLocation = #_sourceLocation) async throws -> Probe {
        let file = try #require(outcome.finished, "\(outcome.events.suffix(2))", sourceLocation: sourceLocation)
        let probe = try await Probe(file.partPath)
        #expect(probe.kinds.sorted() == kinds.sorted(), sourceLocation: sourceLocation)
        #expect(abs(probe.duration - seconds) < 0.5, "\(probe.duration) s", sourceLocation: sourceLocation)
        #expect(file.bytes == WorkingDirectory.size(file.partPath), sourceLocation: sourceLocation)
        #expect(!harness.hasWork, sourceLocation: sourceLocation)
        #expect(outcome.isMerging, sourceLocation: sourceLocation)
        #expect(harness.outputs == [(file.partPath as NSString).lastPathComponent], sourceLocation: sourceLocation)
        return probe
    }

    @Test func V1_transportStreamWithThreeVariants() async throws {
        for height in [180, 270, 360] { try await fixture.ts("v\(height)", height: height) }
        try server.write("master.m3u8", """
            #EXTM3U
            #EXT-X-STREAM-INF:BANDWIDTH=300000,RESOLUTION=320x180
            v180.m3u8
            #EXT-X-STREAM-INF:BANDWIDTH=900000,RESOLUTION=640x360,CODECS="avc1.42c01e,mp4a.40.2"
            v360.m3u8
            #EXT-X-STREAM-INF:BANDWIDTH=600000,RESOLUTION=480x270
            v270.m3u8
            """)
        let harness = try Harness(server.url("master.m3u8"))
        let manifest = try await harness.inspect()
        #expect(manifest.videoOptions.map(\.height) == [180, 360, 270])
        #expect(abs((manifest.duration ?? .zero) / .seconds(1) - Fixture.seconds) < 0.5)
        let outcome = await harness.run()
        let probe = try await check(outcome, harness)
        #expect(probe.streams.first { $0.codec_type == "video" }?.height == 360)
        #expect(probe.format.format_name.contains("mp4"))
        #expect(try server.requests().contains { $0.path.hasSuffix("v3600.ts") })
        #expect(try !server.requests().contains { $0.path.hasSuffix("v2700.ts") })
        #expect(outcome.finished?.partPath.hasSuffix("/movie.macdmpart.mp4") == true)
        // Progress ends exactly at the total.
        let last = try #require(outcome.progress.last)
        #expect(last.received == last.total)
        #expect(last.segments.count == 1 && last.segments.first?.state == .complete)
        #expect(outcome.progress.allSatisfy { $0.received <= $0.total ?? .max })
    }

    @Test func V2_preferredHeight() async throws {
        try await fixture.master()
        var settings = Settings()
        settings.preferredVideoHeight = 300
        let harness = try Harness(server.url("master.m3u8"), settings: settings)
        let probe = try await check(await harness.run(), harness)
        #expect(probe.streams.first { $0.codec_type == "video" }?.height == 270)

        // The numbers of the case itself.
        let options = [360, 720, 1080].map { VideoOption(id: "\($0)", height: $0, bitrate: $0 * 1000) }
        settings.preferredVideoHeight = 720
        #expect(MediaDefaults.selection(for: MediaManifest(kind: .hls, videoOptions: options), settings: settings).videoID == "720")
    }

    @Test func V3_fragmentedMP4WithSeparateAudio() async throws {
        try await fixture.master()
        let harness = try Harness(server.url("master.m3u8"))
        let probe = try await check(await harness.run(), harness)
        #expect(probe.streams.map(\.codec_name).sorted() == ["aac", "h264"])
        // The default sound, not the first one listed.
        #expect(try server.count("en0.m4s") == 1)
        #expect(try server.count("fr0.m4s") == 0)
        #expect(probe.streams.first { $0.codec_type == "audio" }?.tags?["language"] == "eng")
    }

    @Test(arguments: MediaContainer.allCases) func twoLanguagesAndSubtitles(container: MediaContainer) async throws {
        try await fixture.master()
        let harness = try Harness(server.url("master.m3u8"))
        let manifest = try await harness.inspect()
        #expect(manifest.audioOptions.map(\.language) == ["fr", "en"])
        #expect(manifest.audioOptions.map(\.isDefault) == [false, true])
        #expect(manifest.audioOptions.map(\.channels) == [1, 1])
        #expect(manifest.subtitleOptions.map(\.language) == ["en"])
        #expect(manifest.videoOptions.last?.frameRate == 25)
        let selection = MediaSelection(videoID: manifest.videoOptions[0].id, audioIDs: manifest.audioOptions.map(\.id),
                                       subtitleIDs: manifest.subtitleOptions.map(\.id), container: container)
        #expect(manifest.estimatedBytes(for: selection) ?? 0 > 200_000)
        let outcome = await harness.run(selection)
        let probe = try await check(outcome, harness, kinds: ["video", "audio", "audio", "subtitle"])
        #expect(probe.streams.last?.codec_name == (container == .mp4 ? "mov_text" : "webvtt"))
        #expect(probe.streams.filter { $0.codec_type == "audio" }.compactMap { $0.tags?["language"] } == ["fra", "eng"])
        #expect(outcome.finished?.partPath.hasSuffix(".macdmpart.\(container.rawValue)") == true)
        // The cue that is in both pieces is there once, and the times are the original ones.
        let path = try #require(outcome.finished?.partPath)
        let text = try await Tools.run(try #require(Tools.ffmpeg), ["-v", "error", "-nostdin", "-i", path, "-map", "0:s:0", "-f", "webvtt", "-"], in: harness.directory.url)
        #expect(text.contains("00:01.000 --> 00:02.500\nfirst"))
        #expect(text.contains("00:04.000 --> 00:05.000\nsecond"))
        #expect(text.components(separatedBy: "first").count == 2)
    }

    @Test func V4_encryptionWithKeyRotation() async throws {
        try await fixture.encryptedTS("e")
        let harness = try Harness(server.url("e.m3u8"))
        #expect(try await harness.inspect().protection == .aes128)
        #expect(try server.count(".key") == 0)
        _ = try await check(await harness.run(), harness)
        #expect(try server.count("e-0.key") == 1)
        #expect(try server.count("e-1.key") == 1)
    }

    /// The usual layout: the initialisation segment is named before the key, so it is not encrypted.
    @Test func V4_encryptedFragmentedMP4WithAClearBeginning() async throws {
        try await fixture.fmp4Video("c")
        try await fixture.encryptPieces("c")
        let lines = try server.read("c.m3u8").split(separator: "\n")
        let map = try #require(lines.firstIndex { $0.hasPrefix("#EXT-X-MAP") }), key = try #require(lines.firstIndex { $0.hasPrefix("#EXT-X-KEY") })
        try #require(map < key)
        let harness = try Harness(server.url("c.m3u8"))
        _ = try await check(await harness.run(), harness, kinds: ["video"])
        #expect(try server.count("c-init.mp4") == 1)

        // The same with a key of its own for the initialisation segment.
        try await fixture.encryptBeginning("c")
        let other = try Harness(server.url("c.m3u8"))
        _ = try await check(await other.run(), other, kinds: ["video"])
        #expect(try server.count("enc-init.mp4") == 1)
        #expect(try server.count("c-i.key") == 1)
    }

    @Test(arguments: [
        (#"METHOD=SAMPLE-AES,URI="skd://key""#, "FairPlay"),
        (#"METHOD=SAMPLE-AES,URI="k.key""#, "SAMPLE-AES"),
        (#"METHOD=SAMPLE-AES-CTR,URI="k.key",KEYFORMAT="urn:uuid:edef8ba9-79d6-4ace-a3c8-27dcd51d21ed""#, "Widevine"),
        (#"METHOD=AES-128,URI="k.key",KEYFORMAT="com.apple.streamingkeydelivery""#, "FairPlay"),
        (#"METHOD=AES-128,URI="k.key",KEYFORMAT="com.microsoft.playready""#, "PlayReady"),
        (#"METHOD=AES-128,URI="skd://key""#, "FairPlay"),
        (#"METHOD=AES-128,URI="file:///etc/passwd""#, "unknown system"),
    ]) func V5_copyProtectionIsRefused(key: String, system: String) async throws {
        try server.write("x0.ts", "never")
        try server.write("k.key", "never")
        try server.write("x.m3u8", "#EXTM3U\n#EXT-X-TARGETDURATION:2\n#EXT-X-KEY:\(key)\n#EXTINF:2,\nx0.ts\n#EXT-X-ENDLIST\n")
        try server.write("m.m3u8", "#EXTM3U\n#EXT-X-STREAM-INF:BANDWIDTH=1\nx.m3u8\n")
        try server.write("s.m3u8", "#EXTM3U\n#EXT-X-SESSION-KEY:\(key)\n#EXT-X-STREAM-INF:BANDWIDTH=1\nx.m3u8\n")
        for name in ["x.m3u8", "m.m3u8", "s.m3u8"] {
            let harness = try Harness(server.url(name))
            #expect(await failure { _ = try await harness.inspect() } == .drmProtected(system: system))
            #expect(await harness.run().failure == .drmProtected(system: system))
            #expect(harness.outputs.isEmpty)
        }
        #expect(try server.requests().allSatisfy { $0.path.hasSuffix(".m3u8") })
    }

    @Test func V6_liveIsRefused() async throws {
        try server.write("x.m3u8", "#EXTM3U\n#EXT-X-TARGETDURATION:2\n#EXTINF:2,\nx0.ts\n")
        try server.write("m.m3u8", "#EXTM3U\n#EXT-X-STREAM-INF:BANDWIDTH=1\nx.m3u8\n")
        for name in ["x.m3u8", "m.m3u8"] {
            let harness = try Harness(server.url(name))
            #expect(await failure { _ = try await harness.inspect() } == .liveStreamUnsupported)
            #expect(await harness.run().failure == .liveStreamUnsupported)
        }
        #expect(try server.count(".ts") == 0)
    }

    @Test(arguments: [false, true]) func V7_byteRanges(isFragmented: Bool) async throws {
        let extra = ["-hls_flags", "single_file"]
        if isFragmented { try await fixture.fmp4Video("b", extra: extra) } else { try await fixture.ts("b", extra: extra) }
        // With one connection the first reply is known before the second request.
        let harness = try Harness(server.url("b.m3u8")) { if isFragmented { $0.connectionPolicy = .fixed(1) } }
        _ = try await check(await harness.run(), harness, kinds: isFragmented ? ["video"] : ["video", "audio"])

        var expected: [String] = []
        for line in try server.read("b.m3u8").split(separator: "\n") {
            let text = line.hasPrefix("#EXT-X-BYTERANGE:") ? line.dropFirst(17) : line.firstRange(of: "BYTERANGE=\"").map { line[$0.upperBound...].dropLast() }
            guard let numbers = text?.split(separator: "@").compactMap({ Int($0) }), numbers.count == 2 else { continue }
            expected.append("bytes=\(numbers[1])-\(numbers[1] + numbers[0] - 1)")
        }
        #expect(expected.count >= 6)
        let sent = try server.requests().filter { !$0.path.hasSuffix(".m3u8") }
        #expect(Set(sent.compactMap(\.range)) == Set(expected))
        #expect(sent.count == expected.count)
        // Once the first range has said which file it is, the others insist on it.
        if isFragmented { #expect(sent.dropFirst().allSatisfy { $0.headers["if-range"] != nil }) }
    }

    @Test(arguments: [1, 8]) func aFileThatChangesBetweenItsRangesIsNoticed(connections: Int) async throws {
        try await fixture.ts("u", extra: ["-hls_flags", "single_file"])
        try server.addQuery("etag=v&etagflip=3", to: "u.m3u8")
        let harness = try Harness(server.url("u.m3u8")) { $0.connectionPolicy = .fixed(connections) }
        #expect(await harness.run().failure == .manifestChanged)
        #expect(harness.outputs.isEmpty)
    }

    @Test func V8_pauseAndResumeAfterARelaunch() async throws {
        try await fixture.ts("p")
        try server.addQuery("throttle=60000", to: "p.m3u8")
        let first = try Harness(server.url("p.m3u8")) { $0.connectionPolicy = .fixed(2) }
        let paused = await first.run(pausingAt: 0.5)
        let state = try #require(paused.paused)
        #expect(state.receivedBytes > 0)
        let saved = try #require(try WorkingDirectory(paths: first.directory.paths, job: first.job.id).loadState(for: first.job.id))
        let done = saved.tracks[0].pieces.filter(\.isDone)
        #expect(!done.isEmpty && done.count < saved.tracks[0].pieces.count)
        #expect(state.receivedBytes == done.compactMap(\.size).reduce(0, +))
        #expect(first.outputs.isEmpty)
        let before = try server.count(".ts")

        // Nothing is running any more.
        try await Task.sleep(for: .milliseconds(100))
        #expect(try server.count(".ts") == before)

        let second = try first.relaunch()
        _ = try await check(await second.run(), second)
        let later = try server.requests().filter { $0.path.hasSuffix(".ts") }.dropFirst(before).map { String($0.path.split(separator: "/").last ?? "") }
        #expect(Set(later).count == later.count)
        #expect(later.count == saved.tracks[0].pieces.count - done.count)
    }

    @Test func V9_partialPieceIsFetchedAgain() async throws {
        try await fixture.ts("k")
        try server.addQuery("throttle=60000", to: "k.m3u8")
        let first = try Harness(server.url("k.m3u8")) { $0.connectionPolicy = .fixed(2) }
        _ = await first.run(pausingAt: 0.5)
        // As a kill would leave it: half a piece without a record, a recorded piece cut short, and a
        // stray temporary file.
        let folder = first.work.appending(path: "video")
        let saved = try #require(try WorkingDirectory(paths: first.directory.paths, job: first.job.id).loadState(for: first.job.id))
        let done = try #require(saved.tracks[0].pieces.first { $0.isDone })
        let missing = try #require(saved.tracks[0].pieces.last { !$0.isDone })
        try Data("half".utf8).write(to: folder.appending(path: missing.file))
        try Data("half".utf8).write(to: folder.appending(path: missing.file + ".tmp"))
        let whole = try Data(contentsOf: folder.appending(path: done.file))
        try whole.prefix(whole.count / 2).write(to: folder.appending(path: done.file))
        let before = try server.count(".ts")

        let second = try first.relaunch()
        _ = try await check(await second.run(), second)
        let kept = saved.tracks[0].pieces.count(where: \.isDone) - 1
        #expect(try server.count(".ts") - before == saved.tracks[0].pieces.count - kept)
    }

    @Test func V14_missingFFmpeg() async throws {
        try await fixture.ts("n")
        var settings = Settings()
        settings.ffmpegPath = "/nonexistent/ffmpeg"
        let harness = try Harness(server.url("n.m3u8"), settings: settings)
        #expect(await harness.run().failure == .ffmpegMissing)
        #expect(await failure { _ = try await harness.inspect() } == .ffmpegMissing)
        #expect(try server.count(".ts") == 0)
    }

    @Test func V15_theMergeOpensNoSocket() async throws {
        try await fixture.ts("w")
        let directory = try TemporaryDirectory()
        let folder = directory.url.appending(path: "video")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        for index in 0..<6 {
            try FileManager.default.copyItem(at: server.folder.appending(path: "w\(index).ts"), to: folder.appending(path: "\(index).ts"))
        }
        func playlist(_ second: String) throws {
            try Data("#EXTM3U\n#EXT-X-TARGETDURATION:1\n#EXTINF:1,\nvideo/0.ts\n#EXTINF:1,\n\(second)\n#EXT-X-ENDLIST\n".utf8)
                .write(to: directory.url.appending(path: "video.m3u8"))
        }
        let recipe = MergeRecipe(tracks: [.init(id: "main", kind: .video, input: "video.m3u8", isPlaylist: true, codecs: [], carriesAudio: true)],
                                 container: .mp4, duration: 2)
        let merger = Merger(ffmpeg: try #require(Tools.ffmpeg), directory: directory.url)
        let output = directory.url.appending(path: "o.mp4").path(percentEncoded: false)
        try playlist("video/1.ts")
        try await merger.merge(recipe, container: .mp4, to: output) { _ in }
        #expect(try await Probe(output).kinds.count == 2)

        // An address in the playlist makes the merge fail, by the check made before ffmpeg starts.
        let before = try server.requests().count
        for bad in [server.url("w1.ts").absoluteString, "/etc/passwd", "../video/1.ts", "video/../../x.ts", "video/9.ts", "file:video/1.ts"] {
            try playlist(bad)
            await #expect(throws: Merger.Failure.self, "\(bad)") { try await merger.merge(recipe, container: .mp4, to: output) { _ in } }
        }
        // ffmpeg itself would not have asked either.
        try playlist(server.url("w1.ts").absoluteString)
        let arguments = Merger.arguments(recipe, container: .mp4, output: output)
        #expect(arguments.firstIndex(of: "-protocol_whitelist").map { arguments[$0 + 1] } == "file,crypto")
        let result = try await ToolProcess.run(merger.ffmpeg, arguments, in: directory.url) { _ in }
        #expect(result.errors.contains { $0.contains("not on whitelist") })
        #expect(try server.requests().count == before)
        // A piece that is a list of other files is not followed.
        let secret = folder.appending(path: "2.ts").path(percentEncoded: false)
        for list in ["ffconcat version 1.0\nfile \(secret)\n", "#EXTM3U\n#EXT-X-TARGETDURATION:1\n#EXTINF:1,\n\(secret)\n#EXT-X-ENDLIST\n"] {
            try Data(list.utf8).write(to: folder.appending(path: "0.ts"))
            try Data("#EXTM3U\n#EXT-X-TARGETDURATION:1\n#EXTINF:1,\nvideo/0.ts\n#EXT-X-ENDLIST\n".utf8).write(to: directory.url.appending(path: "video.m3u8"))
            await #expect(throws: Merger.Failure.self) { try await merger.merge(recipe, container: .mp4, to: output) { _ in } }
        }
    }

    /// The folder is copied while pieces are arriving, which is what a crash leaves behind.
    @Test func V9_resumeFromTheFolderOfACrash() async throws {
        try await fixture.ts("i")
        try server.addQuery("throttle=40000", to: "i.m3u8")
        let first = try Harness(server.url("i.m3u8")) { $0.connectionPolicy = .fixed(2) }
        let copy = try TemporaryDirectory()
        let isCopied = Mutex(false)
        _ = await first.run { event in
            guard case .progress = event, !isCopied.withLock({ $0 }),
                  let state = try? WorkingDirectory(paths: first.directory.paths, job: first.job.id).loadState(for: first.job.id),
                  state.tracks[0].pieces.contains(where: { $0.isDone }) else { return }
            isCopied.withLock { $0 = true }
            #expect(throws: Never.self) {
                try FileManager.default.createDirectory(at: copy.paths.mediaDirectory, withIntermediateDirectories: true)
                try FileManager.default.copyItem(at: first.work, to: copy.paths.mediaDirectory(first.job.id))
            }
            Task { await first.downloader.cancel(first.job.id, deleteWorkingFiles: true) }
        }
        try #require(isCopied.withLock { $0 })
        let state = try #require(try WorkingDirectory(paths: copy.paths, job: first.job.id).loadState(for: first.job.id))
        let missing = state.tracks[0].pieces.count { !$0.isDone }
        #expect(missing > 0)
        let before = try server.count(".ts")
        let second = try Harness(server.url("i.m3u8"), directory: copy, id: first.job.id)
        _ = try await check(await second.run(), second)
        #expect(try server.count(".ts") - before == missing)
    }

    // MARK: Faults

    @Test func aServerThatNeverRecoversIsAStall() async throws {
        try await fixture.ts("f")
        try server.addQuery("failfirst=1000000", to: "f.m3u8")
        var settings = Settings()
        settings.stallTimeout = 60
        let harness = try Harness(server.url("f.m3u8"), settings: settings, clock: FastClock(factor: 50))
        #expect(await harness.run().failure == .stalled)
    }

    @Test func aMissingDestinationIsNoticedBeforeAnyRequest() async throws {
        let gone = try Harness(server.url("x.m3u8")) { $0.destinationDirectory = "/nonexistent/folder" }
        #expect(await gone.run().failure == .destinationMissing(path: "/nonexistent/folder"))
        let unplugged = try Harness(server.url("x.m3u8")) { $0.destinationDirectory = "/Volumes/macdm-test-not-there/folder" }
        let outcome = await unplugged.run()
        #expect(outcome.warnings == [.pausing(.volumeUnavailable)])
        #expect(outcome.paused != nil)
        #expect(try server.requests().isEmpty)
    }

    @Test func aDamagedPieceIsMentioned() async throws {
        try await fixture.ts("j")
        for index in 2..<6 { try Data(repeating: 0, count: 20_000).write(to: server.folder.appending(path: "j\(index).ts")) }
        let harness = try Harness(server.url("j.m3u8"))
        let outcome = await harness.run()
        let isMentioned = outcome.warnings.contains { if case .media(let text) = $0 { text.contains("shorter") } else { false } }
        #expect(isMentioned || outcome.failure != nil, "\(outcome.events.suffix(2))")
    }

    @Test func aMissingPieceFailsTheJobAndKeepsTheRest() async throws {
        try await fixture.ts("m")
        try FileManager.default.removeItem(at: server.folder.appending(path: "m5.ts"))
        let harness = try Harness(server.url("m.m3u8")) { $0.connectionPolicy = .fixed(1) }
        let outcome = await harness.run()
        #expect(outcome.failure == .httpStatus(404, host: "127.0.0.1"))
        #expect(harness.hasWork)
        #expect(harness.outputs.isEmpty)
        // Once the server has it again, only what is missing is fetched.
        try FileManager.default.copyItem(at: server.folder.appending(path: "m4.ts"), to: server.folder.appending(path: "m5.ts"))
        let before = try server.count("m0.ts")
        let again = try harness.relaunch()
        #expect(await again.run().finished != nil)
        #expect(try server.count("m0.ts") == before)
    }

    @Test func aPieceThatFailsTwiceIsRetried() async throws {
        try await fixture.ts("r")
        try server.addQuery("failfirst=2", to: "r.m3u8") { $0 == "r2.ts" }
        let harness = try Harness(server.url("r.m3u8"), clock: FastClock(factor: 20))
        _ = try await check(await harness.run(), harness)
        #expect(try server.count("r2.ts") == 3)
        #expect(try server.count("r1.ts") == 1)
    }

    @Test func aPieceThatIsAlwaysCutOffFails() async throws {
        try await fixture.ts("c")
        try server.addQuery("chunked=1&dropafter=1000", to: "c.m3u8") { $0 == "c1.ts" }
        let harness = try Harness(server.url("c.m3u8"), clock: FastClock(factor: 20))
        guard case .protocolViolation = await harness.run().failure else { Issue.record("a shortened piece was accepted"); return }
        #expect(!FileManager.default.fileExists(atPath: harness.work.appending(path: "video/00001.ts").path(percentEncoded: false)))
    }

    @Test func refusedConnectionsLowerTheirNumber() async throws {
        // The option counts by name, so every piece is a range of one file here.
        try await fixture.ts("one", extra: ["-hls_flags", "single_file"])
        try server.addQuery("maxconns=2&throttle=400000", to: "one.m3u8")
        let harness = try Harness(server.url("one.m3u8"), clock: FastClock(factor: 10))
        let outcome = await harness.run()
        _ = try await check(outcome, harness)
        #expect(outcome.warnings.contains { if case .connectionsRefused = $0 { true } else { false } })
    }

    @Test func expiredAddressesAreRenewedFromThePlaylist() async throws {
        try await fixture.ts("x")
        try server.addQuery("status=403", to: "x.m3u8", savingAs: "old.m3u8") { $0 > "x2.ts" }
        let harness = try Harness(server.url("old.m3u8", ["swapafter": "1", "swapwith": "x.m3u8"]))
        let outcome = await harness.run()
        _ = try await check(outcome, harness)
        #expect(outcome.warnings.contains(.linkRefreshed(host: "127.0.0.1")))
        #expect(try server.count("old.m3u8") == 2)
        #expect(try server.count("x0.ts") == 1)
    }

    @Test func addressesThatStayExpiredFailTheJob() async throws {
        try await fixture.ts("y")
        try server.addQuery("status=403", to: "y.m3u8")
        let harness = try Harness(server.url("y.m3u8"))
        #expect(await harness.run().failure == .linkExpired(host: "127.0.0.1"))
        #expect(try server.count("y.m3u8") == 2)
    }

    @Test func aPlaylistThatChangedIsNotMixed() async throws {
        try await fixture.ts("z")
        let whole = try server.read("z.m3u8")
        try server.write("shorter.m3u8", whole.replacingOccurrences(of: "#EXTINF:1.000000,\nz3.ts\n", with: ""))
        try #require(try server.read("shorter.m3u8") != whole)
        // While running.
        try server.addQuery("status=403", to: "z.m3u8", savingAs: "old.m3u8") { $0 > "z2.ts" }
        let running = try Harness(server.url("old.m3u8", ["swapafter": "1", "swapwith": "shorter.m3u8"]))
        #expect(await running.run().failure == .manifestChanged)
        #expect(running.hasWork)

        // Between two runs.
        try server.addQuery("throttle=60000", to: "z.m3u8", savingAs: "slow.m3u8")
        let first = try Harness(server.url("slow.m3u8")) { $0.connectionPolicy = .fixed(2) }
        _ = await first.run(pausingAt: 0.4)
        try server.write("slow.m3u8", try server.read("shorter.m3u8"))
        let second = try first.relaunch()
        #expect(await second.run().failure == .manifestChanged)
        #expect(second.hasWork)
        // "Download it again": the queue discards the files first.
        await second.downloader.cancel(second.job.id, deleteWorkingFiles: true)
        #expect(!second.hasWork)
        #expect(await second.run().finished != nil)
    }

    // MARK: Control

    @Test func cancelRemovesTheWorkingDirectory() async throws {
        try await fixture.ts("d")
        try server.addQuery("throttle=30000", to: "d.m3u8")
        let harness = try Harness(server.url("d.m3u8"))
        let isCancelling = Mutex(false)
        let outcome = await harness.run { event in
            guard case .progress(let progress) = event, progress.received > 0, !isCancelling.withLock({ $0 }) else { return }
            isCancelling.withLock { $0 = true }
            #expect(harness.hasWork)
            Task { await harness.downloader.cancel(harness.job.id, deleteWorkingFiles: true) }
        }
        if case .progress = outcome.events.last {} else { Issue.record("the stream should just end") }
        await harness.downloader.cancel(harness.job.id, deleteWorkingFiles: true)
        #expect(!harness.hasWork)
        #expect(harness.outputs.isEmpty)
        let count = try server.requests().count
        try await Task.sleep(for: .milliseconds(200))
        #expect(try server.requests().count == count)
    }

    /// Stands in for ffmpeg: says who it is and then hangs.
    private func hangingTool(_ directory: TemporaryDirectory) throws -> (tool: FixedTool, pid: URL) {
        let script = directory.url.appending(path: "slow-tool")
        let pid = directory.url.appending(path: "pid")
        try Data("#!/bin/sh\necho $$ > '\(pid.path(percentEncoded: false))'\nexec sleep 60\n".utf8).write(to: script)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: script.path(percentEncoded: false))
        return (FixedTool(path: script.path(percentEncoded: false)), pid)
    }

    private func runUntilMerging(_ harness: Harness, pid: URL, then action: @escaping @Sendable () async -> Void) async throws -> (Outcome, pid_t) {
        let outcome = await harness.run { event in
            guard case .merging = event else { return }
            Task {
                while (try? String(contentsOf: pid, encoding: .utf8))?.hasSuffix("\n") != true { try? await Task.sleep(for: .milliseconds(5)) }
                await action()
            }
        }
        let number = try #require(pid_t(try String(contentsOf: pid, encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines)))
        return (outcome, number)
    }

    @Test func pauseAndCancelDuringTheMergeEndTheTool() async throws {
        try await fixture.ts("g")
        let folder = try TemporaryDirectory()
        let (tool, pid) = try hangingTool(folder)
        let harness = try Harness(server.url("g.m3u8"), tools: tool)
        let (paused, first) = try await runUntilMerging(harness, pid: pid) { await harness.downloader.pause(harness.job.id) }
        #expect(paused.paused != nil)
        #expect(kill(first, 0) != 0, "the tool is still running")
        #expect(harness.hasWork)
        #expect(harness.outputs.isEmpty)

        try FileManager.default.removeItem(at: pid)
        let again = try harness.relaunch()
        let requests = try server.requests().count
        let (_, second) = try await runUntilMerging(again, pid: pid) { await again.downloader.cancel(again.job.id, deleteWorkingFiles: true) }
        #expect(kill(second, 0) != 0, "the tool is still running")
        await again.downloader.cancel(again.job.id, deleteWorkingFiles: true)
        #expect(!again.hasWork)
        #expect(again.outputs.isEmpty)
        // Every piece was there, so the server was not asked again.
        #expect(try server.requests().count == requests)
    }

    @Test func completePiecesAreMergedWithoutTheServer() async throws {
        try await fixture.encryptedTS("o")
        let broken = FixedTool(path: "/usr/bin/false")
        let harness = try Harness(server.url("o.m3u8"), tools: broken)
        guard case .mergeFailed = await harness.run().failure else { Issue.record("expected a failed merge"); return }
        #expect(harness.hasWork)
        #expect(harness.outputs.isEmpty)
        let requests = try server.requests().count
        let again = try harness.relaunch(tools: ToolLocator())
        let file = try #require(await again.run().finished)
        #expect(try server.requests().count == requests)
        #expect(try await Probe(file.partPath).kinds.count == 2)

        // The app stopped before post-processing: the merged file is handed over again.
        #expect(await again.run().finished?.partPath == file.partPath)
        #expect(try server.requests().count == requests)
        // Post-processing has taken it: the job starts over, and the old marker goes.
        try FileManager.default.moveItem(atPath: file.partPath, toPath: file.partPath + ".final")
        #expect(await again.run().finished != nil)
        #expect(try server.requests().count > requests)
    }

    @Test func mp4FallsBackToMKV() async throws {
        try await fixture.trueHD("h")
        let harness = try Harness(server.url("h.m3u8"))
        let outcome = await harness.run()
        let file = try #require(outcome.finished, "\(String(describing: outcome.failure?.detail))")
        #expect(file.partPath.hasSuffix(".macdmpart.mkv"))
        #expect(try await Probe(file.partPath).format.format_name.contains("matroska"))
        #expect(outcome.warnings.contains { if case .media = $0 { true } else { false } })
        #expect(harness.outputs.count == 1)
    }

    @Test(.timeLimit(.minutes(1))) func speedLimitIsHonoured() async throws {
        try await fixture.ts("l")
        let bytes = try (0..<6).reduce(0) { try $0 + Data(contentsOf: server.folder.appending(path: "l\($1).ts")).count }
        let limit = Int64(bytes / 3)
        let harness = try Harness(server.url("l.m3u8")) { $0.speedLimit = limit }
        let clock = ContinuousClock()
        let started = clock.now
        let outcome = await harness.run()
        #expect(outcome.finished != nil)
        let seconds = (clock.now - started) / .seconds(1)
        // The burst is a quarter of a second or 64 KiB, whichever is more.
        let expected = Double(Int64(bytes) - max(limit / 4, 65_536)) / Double(limit)
        #expect(seconds > expected * 0.9)
        #expect(outcome.progress.contains { $0.limiterActive })
    }

    @Test func cookiesReachEveryRequest() async throws {
        try await fixture.encryptedTS("a")
        try server.addQuery("cookie=sid:1", to: "a.m3u8")
        let secrets = JobSecrets(cookie: "sid=1")
        let harness = try Harness(server.url("a.m3u8", ["cookie": "sid:1"]))
        #expect(await failure { _ = try await harness.inspect() } == .linkExpired(host: "127.0.0.1"))
        _ = try await harness.downloader.inspect(harness.job.sources[0].url, context: RequestContext(), secrets: secrets)
        #expect(try server.requests().last?.headers["cookie"] == "sid=1")
    }

    @Test func theSameJobRunsOnce() async throws {
        try await fixture.ts("t")
        try server.addQuery("throttle=60000", to: "t.m3u8")
        let harness = try Harness(server.url("t.m3u8"))
        let outcome = await harness.run { event in
            guard case .probed = event else { return }
            #expect(await harness.run().failure == .jobAlreadyRunning)
            await harness.downloader.pause(harness.job.id)
        }
        #expect(outcome.paused != nil)
        await harness.downloader.pause(UUID())
    }
}
