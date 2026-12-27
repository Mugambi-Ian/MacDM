import Foundation
import MacDMEngine
@testable import MacDMMedia
import MacDMModels
import MacDMStore
import MacDMTestSupport
import Synchronization
import Testing

extension FFmpegTests {
    @Suite struct DASHAcceptanceTests {
        private let server: TestServer
        private let fixture: Fixture

        init() async throws {
            server = try await TestServer()
            fixture = Fixture(server: server)
        }

        private func sent(_ ending: String = ".m4s") throws -> [String] {
            try server.requests().map(\.path).filter { $0.hasSuffix(ending) }.map { String($0.split(separator: "/").last ?? "") }
        }

        /// Adds a query to every template of a manifest.
        private func addQuery(_ query: String, to name: String, savingAs other: String? = nil) throws {
            let text = try server.read(name).replacingOccurrences(of: ".m4s\"", with: ".m4s?\(query.replacingOccurrences(of: "&", with: "&amp;"))\"")
            try server.write(other ?? name, text)
        }

        private func hasWarning(_ outcome: Outcome, _ part: String) -> Bool {
            outcome.warnings.contains { if case .media(let text) = $0 { text.contains(part) } else { false } }
        }

        // MARK: Forms of address

        @Test func V10_templateWithNumber() async throws {
            try await fixture.dash("n", .number, heights: [180, 360, 270])
            try #require(try server.read("n.mpd").contains("$Number%05d$"))
            let harness = try Harness(server.url("n.mpd"))
            let manifest = try await harness.inspect()
            #expect(manifest.kind == .dash)
            #expect(manifest.videoOptions.map(\.height) == [180, 360, 270])
            #expect(manifest.videoOptions.map(\.frameRate) == [25, 25, 25])
            #expect(manifest.audioOptions.map(\.channels) == [1])
            #expect(manifest.duration == .seconds(6))
            #expect(manifest.protection == .none && !manifest.isLive)
            let selection = MediaDefaults.selection(for: manifest, settings: Settings())
            #expect(manifest.estimatedBytes(for: selection) ?? 0 > 300_000)

            let outcome = await harness.run()
            let probe = try await check(outcome, harness)
            #expect(probe.streams.map(\.codec_name).sorted() == ["aac", "h264"])
            #expect(probe.streams.first { $0.codec_type == "video" }?.height == 360)
            #expect(probe.format.format_name.contains("mp4"))
            #expect(probe.streams.first { $0.codec_type == "audio" }?.tags?["language"] == "eng")
            #expect(try Set(sent()).isDisjoint(with: try fixture.pieces("n-0-")))
            #expect(try Set(sent()).isSuperset(of: try fixture.pieces("n-1-")))
            let last = try #require(outcome.progress.last)
            #expect(last.received == last.total)
            #expect(outcome.finished?.partPath.hasSuffix("/movie.macdmpart.mp4") == true)
        }

        @Test func V11_timelineWithTimeAndRepeats() async throws {
            try await fixture.dash("t", .timeline)
            let text = try server.read("t.mpd")
            try #require(text.contains("$Time$") && text.contains(" r=\""))
            let harness = try Harness(server.url("t.mpd"))
            _ = try await check(await harness.run(), harness)
            // Exactly the pieces that ffmpeg made, each once.
            let expected = try fixture.pieces("t-").union(["t-0-init.m4s", "t-1-init.m4s"])
            #expect(expected.count >= 14)
            #expect(try sent().sorted() == expected.sorted())
        }

        @Test func segmentListWithRanges() async throws {
            try await fixture.dash("l", .list)
            let text = try server.read("l.mpd")
            try #require(text.contains("<SegmentURL mediaRange="))
            let harness = try Harness(server.url("l.mpd"))
            _ = try await check(await harness.run(), harness)
            let expected = text.split(separator: "\"").filter { $0.contains("-") && $0.utf8.allSatisfy { (48...57).contains($0) || $0 == 45 } }
            // Every other one is the range of an index, which is not needed.
            let ranges = Set(try server.requests().compactMap(\.range))
            #expect(!ranges.isEmpty && ranges.isSubset(of: Set(expected.map { "bytes=\($0)" })))
        }

        private func singleFiles(_ query: String = "", large: Bool = false) async throws {
            let index = try await fixture.indexed("one.mp4", video: true, extra: large ? ["-s", "1280x720", "-qp", "8"] : [])
            let other = try await fixture.indexed("one.m4a", video: false)
            try server.write("one.mpd", Fixture.mpd("""
                <Period>
                  <AdaptationSet mimeType="video/mp4"><Representation id="v" codecs="avc1.64" bandwidth="500000" width="640" height="360">
                    <BaseURL>one.mp4\(query)</BaseURL><SegmentBase indexRange="\(index)"><Initialization range="0-500"/></SegmentBase>
                  </Representation></AdaptationSet>
                  <AdaptationSet mimeType="audio/mp4"><Representation id="a" codecs="mp4a.40.2" bandwidth="69000">
                    <BaseURL>one.m4a\(query)</BaseURL><SegmentBase indexRange="\(other)"/>
                  </Representation></AdaptationSet>
                </Period>
                """))
        }

        @Test func segmentBaseIsFetchedInRanges() async throws {
            try await singleFiles(large: true)
            let size = try #require(WorkingDirectory.size(server.folder.appending(path: "one.mp4").path(percentEncoded: false)))
            try #require(size > DASHFormat.chunkBytes)
            let harness = try Harness(server.url("one.mpd"))
            _ = try await check(await harness.run(), harness)
            let ranges = try server.requests().filter { $0.path.hasSuffix("one.mp4") }.compactMap(\.range)
            #expect(try Set(ranges) == Set(["bytes=0-0"] + DASHFormat.chunks(size).map { "bytes=\($0.lowerBound)-\($0.upperBound - 1)" }))
        }

        @Test func aServerWithoutRangesGivesTheWholeFile() async throws {
            try await singleFiles("?norange=1")
            let harness = try Harness(server.url("one.mpd"))
            _ = try await check(await harness.run(), harness)
        }

        @Test func aSingleFileThatChangedIsNotMixed() async throws {
            try await singleFiles("?throttle=2000000", large: true)
            let first = try Harness(server.url("one.mpd")) { $0.connectionPolicy = .fixed(2) }
            let paused = await first.run(pausingAt: 0.3)
            #expect(paused.paused?.receivedBytes ?? 0 > 0)
            // The same size, another time.
            try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSince1970: 1_000_000)],
                                                  ofItemAtPath: server.folder.appending(path: "one.mp4").path(percentEncoded: false))
            let second = try first.relaunch()
            #expect(await second.run().failure == .manifestChanged)
            #expect(second.hasWork)
        }

        // MARK: Languages and subtitles

        @Test(arguments: MediaContainer.allCases) func twoLanguagesAndSubtitles(container: MediaContainer) async throws {
            try await fixture.dash("m", .timeline, languages: ["en", "fr"])
            try server.write("en.vtt", "WEBVTT\n\n00:01.000 --> 00:02.500\nfirst\n\n00:04.000 --> 00:05.000\nsecond\n")
            try server.write("de.ttml", "<tt xmlns=\"http://www.w3.org/ns/ttml\"/>")
            try server.write("m.mpd", try server.read("m.mpd").replacingOccurrences(of: "</Period>", with: """
                <AdaptationSet mimeType="text/vtt" lang="en"><Label>English</Label><Representation id="s" bandwidth="100"><BaseURL>en.vtt</BaseURL></Representation></AdaptationSet>
                <AdaptationSet mimeType="application/ttml+xml" lang="de"><Representation id="d" bandwidth="100"><BaseURL>de.ttml</BaseURL></Representation></AdaptationSet>
                </Period>
                """))
            let harness = try Harness(server.url("m.mpd"))
            let manifest = try await harness.inspect()
            #expect(manifest.audioOptions.map { $0.language.flatMap { Locale.Language(identifier: $0).languageCode?.identifier(.alpha3) } } == ["eng", "fra"])
            #expect(manifest.audioOptions.map(\.isDefault) == [true, true])
            #expect(manifest.subtitleOptions == [SubtitleOption(id: "en-english", language: "en", name: "English")])
            let outcome = await harness.run(MediaSelection(videoID: manifest.videoOptions[0].id, audioIDs: manifest.audioOptions.map(\.id),
                                                           subtitleIDs: ["en-english"], container: container))
            let probe = try await check(outcome, harness, kinds: ["video", "audio", "audio", "subtitle"])
            #expect(probe.streams.last?.codec_name == (container == .mp4 ? "mov_text" : "webvtt"))
            #expect(probe.streams.filter { $0.codec_type == "audio" }.compactMap { $0.tags?["language"] } == ["fra", "eng"].reversed())
            #expect(hasWarning(outcome, "not WebVTT were left out: “de”"))
            #expect(try server.count("de.ttml") == 0)
            #expect(!hasWarning(outcome, "shorter"))
            try await expectSubtitles(outcome, harness, [("first", 1), ("second", 4)])
        }

        /// Where each text begins. Matroska has no edit list, so there everything together is later by
        /// the encoder's 21 ms of silence before the sound.
        private func expectSubtitles(_ outcome: Outcome, _ harness: Harness, _ expected: [(text: String, seconds: Double)]) async throws {
            let path = try #require(outcome.finished?.partPath)
            let text = try await Tools.run(try #require(Tools.ffmpeg), ["-v", "error", "-nostdin", "-i", path, "-map", "0:s:0", "-f", "webvtt", "-"], in: harness.directory.url)
            let lines = text.split(separator: "\n").map(String.init)
            for (name, seconds) in expected {
                let line = try #require(lines.firstIndex(of: name), "\(text)")
                let start = try #require(WebVTTJoiner.time(String(lines[line - 1].prefix { $0 != " " })))
                #expect(abs(Double(start) / 1000 - seconds) < 0.05, "\(name) at \(start) ms")
            }
        }

        @Test func onlyOneLanguageIsFetchedByDefault() async throws {
            try await fixture.dash("o", .number, languages: ["en", "fr"])
            let harness = try Harness(server.url("o.mpd"))
            let manifest = try await harness.inspect()
            _ = try await check(await harness.run(), harness)
            let chosen = MediaDefaults.selection(for: manifest, settings: Settings()).audioIDs
            #expect(chosen.count == 1)
            #expect(try Set(sent().compactMap { $0.split(separator: "-").dropFirst().first }).count == 2)
        }

        // MARK: Periods

        @Test(arguments: MediaContainer.allCases) func twoPeriodsBecomeOneFile(container: MediaContainer) async throws {
            // Both begin at 0 on their own clocks, and were encoded differently.
            try await fixture.dash("p", .number)
            try await fixture.dash("q", .number, seconds: 4, extra: ["-preset", "medium", "-bf", "2"])
            func subtitleSet(_ name: String) -> String {
                "<AdaptationSet mimeType=\"text/vtt\" lang=\"en\"><Representation id=\"s\"><BaseURL>\(name).vtt</BaseURL></Representation></AdaptationSet>"
            }
            try server.write("p.vtt", "WEBVTT\n\n00:01.000 --> 00:02.000\nfirst\n")
            try server.write("q.vtt", "WEBVTT\n\n00:01.000 --> 00:02.000\nsecond\n")
            try server.write("two.mpd", Fixture.mpd("""
                <Period id="1" duration="PT6S">\(Fixture.numbered("p", id: "1"))\(subtitleSet("p"))</Period>
                <Period id="2" duration="PT4S">\(Fixture.numbered("q", id: "2"))\(subtitleSet("q"))</Period>
                """, duration: 10))
            let harness = try Harness(server.url("two.mpd"))
            let manifest = try await harness.inspect()
            #expect(manifest.duration == .seconds(10))
            #expect(manifest.videoOptions.count == 1)
            let outcome = await harness.run(MediaSelection(videoID: manifest.videoOptions[0].id, audioIDs: manifest.audioOptions.map(\.id),
                                                           subtitleIDs: manifest.subtitleOptions.map(\.id), container: container))
            let probe = try await check(outcome, harness, kinds: ["video", "audio", "subtitle"], seconds: 10)
            #expect(outcome.warnings.isEmpty, "\(outcome.warnings)")
            #expect(probe.format.format_name.contains(container == .mp4 ? "mp4" : "matroska"))
            try await expectSubtitles(outcome, harness, [("first", 1), ("second", 7)])
            // Every frame of both, in order and evenly spaced.
            let path = try #require(outcome.finished?.partPath)
            let times = try await Tools.run(try #require(Tools.ffprobe), ["-v", "error", "-select_streams", "v:0", "-show_entries", "frame=pts_time", "-of", "csv=p=0", path], in: harness.directory.url)
                .split(separator: "\n").compactMap { Double($0.trimmingCharacters(in: ["," , " "])) }
            #expect(times.count == 250)
            for (a, b) in zip(times, times.dropFirst()) where !(0.01...0.15).contains(b - a) { Issue.record("a jump from \(a) to \(b)") }
        }

        @Test func periodsThatDoNotFitAreMentioned() async throws {
            try await fixture.dash("p", .number)
            try await fixture.dash("q", .number, heights: [270], seconds: 2)
            try server.write("two.mpd", Fixture.mpd("""
                <Period duration="PT6S">\(Fixture.numbered("p"))</Period>
                <Period duration="PT2S">\(Fixture.numbered("q", height: 270))</Period>
                """, duration: 8))
            let harness = try Harness(server.url("two.mpd"))
            #expect(try await harness.inspect().duration == .seconds(6))
            let outcome = await harness.run()
            _ = try await check(outcome, harness)
            #expect(hasWarning(outcome, "only the first one is saved"))
            #expect(try sent().allSatisfy { $0.hasPrefix("p-") })
        }

        // MARK: Refusals

        @Test(arguments: [
            ("urn:uuid:edef8ba9-79d6-4ace-a3c8-27dcd51d21ed", "Widevine"), ("urn:uuid:9A04F079-9840-4286-AB92-E65BE0885F95", "PlayReady"),
            ("urn:uuid:94ce86fb-07ff-4f43-adb8-93d2fa968ca2", "FairPlay"), ("urn:uuid:e2719d58-a985-b3c9-781a-b030af78d30e", "ClearKey"),
            ("urn:mpeg:dash:mp4protection:2011", "unknown system"), ("urn:mpeg:dash:sea:2012", "unknown system"),
        ]) func V12_copyProtectionIsRefused(scheme: String, system: String) async throws {
            let general = "<ContentProtection schemeIdUri=\"urn:mpeg:dash:mp4protection:2011\" value=\"cenc\"/>"
            let protection = general + "<ContentProtection schemeIdUri=\"\(scheme)\"/>"
            let plain = Fixture.numbered("x")
            for (index, text) in [
                Fixture.mpd("<Period>\(Fixture.numbered("x", protection: protection))</Period>"),
                Fixture.mpd("<Period>\(plain.replacingOccurrences(of: "</Representation>", with: "\(protection)</Representation>"))</Period>"),
                Fixture.mpd("<Period>\(protection)\(plain)</Period>"),
                Fixture.mpd("<Period duration=\"PT3S\">\(plain)</Period><Period>\(Fixture.numbered("x", protection: protection))</Period>"),
            ].enumerated() {
                try server.write("x\(index).mpd", text)
                let harness = try Harness(server.url("x\(index).mpd"))
                #expect(await failure { _ = try await harness.inspect() } == .drmProtected(system: system))
                #expect(await harness.run().failure == .drmProtected(system: system))
                #expect(harness.outputs.isEmpty)
            }
            #expect(EngineError.drmProtected(system: "Widevine").jobError().message == "This video is copy-protected (Widevine) and can't be downloaded.")
            #expect(try sent().isEmpty)
        }

        @Test func V13_liveIsRefused() async throws {
            try server.write("x.mpd", Fixture.mpd("<Period>\(Fixture.numbered("x"))</Period>", type: "dynamic", duration: nil))
            let harness = try Harness(server.url("x.mpd"))
            #expect(await failure { _ = try await harness.inspect() } == .liveStreamUnsupported)
            #expect(await harness.run().failure == .liveStreamUnsupported)
            #expect(try sent().isEmpty)
        }

        // MARK: Containers

        @Test func webMBecomesMKV() async throws {
            try await fixture.dash("w", .number, type: "webm", codecs: ["-c:v", "libvpx-vp9", "-deadline", "realtime", "-cpu-used", "8", "-c:a", "libopus"])
            try #require(try server.read("w.mpd").contains("video/webm"))
            let harness = try Harness(server.url("w.mpd"))
            let outcome = await harness.run()
            let probe = try await check(outcome, harness)
            #expect(probe.streams.map(\.codec_name).sorted() == ["opus", "vp9"])
            #expect(probe.format.format_name.contains("matroska"))
            #expect(outcome.finished?.partPath.hasSuffix(".macdmpart.mkv") == true)
            #expect(hasWarning(outcome, "saved as MKV"))
        }

        /// Transport streams with the sound inside, whose codec does not go into MP4.
        @Test func partsThatNeedMKVFallBack() async throws {
            try await fixture.trueHD("h")
            let period = """
                <Period duration="PT2S"><AdaptationSet contentType="video" mimeType="video/mp2t">
                  <Representation id="v" width="320" height="180" bandwidth="900000"><BaseURL>h0.ts</BaseURL></Representation>
                </AdaptationSet></Period>
                """
            try server.write("h.mpd", Fixture.mpd(period + period, duration: 4))
            let harness = try Harness(server.url("h.mpd"))
            let outcome = await harness.run()
            let probe = try await check(outcome, harness, seconds: 4)
            #expect(probe.streams.map(\.codec_name).sorted() == ["h264", "truehd"])
            #expect(outcome.finished?.partPath.hasSuffix(".macdmpart.mkv") == true)
            #expect(hasWarning(outcome, "saved as MKV"))
        }

        // MARK: Faults

        @Test func aMissingPieceFailsTheJobAndKeepsTheRest() async throws {
            try await fixture.dash("m", .number)
            let piece = server.folder.appending(path: "m-0-00003.m4s"), aside = server.folder.appending(path: "aside")
            try FileManager.default.moveItem(at: piece, to: aside)
            let harness = try Harness(server.url("m.mpd")) { $0.connectionPolicy = .fixed(1) }
            #expect(await harness.run().failure == .httpStatus(404, host: "127.0.0.1"))
            #expect(harness.hasWork && harness.outputs.isEmpty)
            try FileManager.default.moveItem(at: aside, to: piece)
            let before = try server.count("m-0-00001.m4s")
            let again = try harness.relaunch()
            _ = try await check(await again.run(), again)
            #expect(try server.count("m-0-00001.m4s") == before)
        }

        /// The manifest gives the length of the longer track.
        @Test func aCalculatedLastPieceMayBeMissing() async throws {
            try await fixture.dash("e", .number)
            try server.write("e.mpd", try server.read("e.mpd").replacingOccurrences(of: "PT6.0S", with: "PT6.1S"))
            try #require(try !fixture.pieces("e-0-").contains("e-0-00007.m4s"))
            let harness = try Harness(server.url("e.mpd")) { $0.connectionPolicy = .fixed(1) }
            _ = try await check(await harness.run(), harness)
            #expect(try server.count("e-0-00007.m4s") == 1)
        }

        @Test func aPieceThatFailsTwiceIsRetried() async throws {
            try await fixture.dash("r", .timeline)
            try addQuery("failfirst=2", to: "r.mpd")
            let harness = try Harness(server.url("r.mpd"), clock: FastClock(factor: 20))
            _ = try await check(await harness.run(), harness)
            #expect(try server.count("r-0-0.m4s") == 3)
        }

        @Test func aManifestThatChangedIsNotMixed() async throws {
            try await fixture.dash("z", .timeline)
            let whole = try server.read("z.mpd")
            // As many pieces as before, at other times.
            let changed = whole.replacingOccurrences(of: "<S t=\"0\"", with: "<S t=\"1\"")
            try #require(changed != whole)
            try addQuery("throttle=60000", to: "z.mpd")
            let first = try Harness(server.url("z.mpd")) { $0.connectionPolicy = .fixed(2) }
            _ = await first.run(pausingAt: 0.4)
            try server.write("z.mpd", changed)
            let second = try first.relaunch()
            #expect(await second.run().failure == .manifestChanged)
            #expect(second.hasWork)
            await second.downloader.cancel(second.job.id, deleteWorkingFiles: true)
            #expect(!second.hasWork)

            // While running, when the addresses have expired.
            try server.write("new.mpd", changed)
            try server.write("old.mpd", whole)
            try addQuery("status=403", to: "old.mpd")
            let running = try Harness(server.url("old.mpd", ["swapafter": "1", "swapwith": "new.mpd"]))
            #expect(await running.run().failure == .manifestChanged)
        }

        @Test func expiredAddressesAreRenewed() async throws {
            try await fixture.dash("x", .timeline)
            try addQuery("status=403", to: "x.mpd", savingAs: "old.mpd")
            let harness = try Harness(server.url("old.mpd", ["swapafter": "1", "swapwith": "x.mpd"]))
            let outcome = await harness.run()
            _ = try await check(outcome, harness)
            #expect(outcome.warnings.contains(.linkRefreshed(host: "127.0.0.1")))
        }

        // MARK: Control

        @Test func pauseAndResumeAfterARelaunch() async throws {
            try await fixture.dash("p", .timeline)
            try addQuery("throttle=60000", to: "p.mpd")
            let first = try Harness(server.url("p.mpd")) { $0.connectionPolicy = .fixed(2) }
            let paused = await first.run(pausingAt: 0.5)
            #expect(paused.paused?.receivedBytes ?? 0 > 0)
            let saved = try #require(try WorkingDirectory(paths: first.directory.paths, job: first.job.id).loadState(for: first.job.id))
            let pieces = saved.tracks.flatMap(\.pieces)
            let done = pieces.count(where: \.isDone)
            #expect(done > 0 && done < pieces.count)
            let before = try sent().count
            let second = try first.relaunch()
            _ = try await check(await second.run(), second)
            let later = try sent().dropFirst(before)
            #expect(Set(later).count == later.count)
            #expect(later.count == pieces.count - done)
        }

        @Test func aCheckpointRecordsPiecesAtOnce() async throws {
            try await fixture.dash("c", .timeline)
            try addQuery("throttle=60000", to: "c.mpd")
            // The first regular record comes after two seconds; the first piece is there well before.
            let harness = try Harness(server.url("c.mpd")) { $0.connectionPolicy = .fixed(2) }
            let work = WorkingDirectory(paths: harness.directory.paths, job: harness.job.id)
            func recorded() throws -> Int { try work.loadState(for: harness.job.id)?.tracks.flatMap(\.pieces).count(where: \.isDone) ?? 0 }
            let isChecked = Mutex(false)
            let outcome = await harness.run { event in
                guard case .progress(let progress) = event, !isChecked.withLock({ $0 }), progress.segments.contains(where: { $0.state == .complete }) else { return }
                isChecked.withLock { $0 = true }
                #expect(throws: Never.self) { try #require(try recorded() == 0) }
                // Several at once, as sleep and the regular record may coincide.
                async let a: Void = harness.downloader.checkpoint()
                async let b: Void = harness.downloader.checkpoint()
                _ = await (a, b)
                #expect(throws: Never.self) { try #require(try recorded() > 0) }
            }
            #expect(isChecked.withLock { $0 })
            // The job was not disturbed.
            _ = try await check(outcome, harness)
            await harness.downloader.checkpoint()
            #expect(!harness.hasWork)
        }

        @Test func cancelRemovesTheWorkingDirectory() async throws {
            try await fixture.dash("d", .number)
            try addQuery("throttle=30000", to: "d.mpd")
            let harness = try Harness(server.url("d.mpd"))
            let isCancelling = Mutex(false)
            _ = await harness.run { event in
                guard case .progress(let progress) = event, progress.received > 0, !isCancelling.withLock({ $0 }) else { return }
                isCancelling.withLock { $0 = true }
                #expect(harness.hasWork)
                Task { await harness.downloader.cancel(harness.job.id, deleteWorkingFiles: true) }
            }
            await harness.downloader.cancel(harness.job.id, deleteWorkingFiles: true)
            #expect(!harness.hasWork && harness.outputs.isEmpty)
            let count = try server.requests().count
            try await Task.sleep(for: .milliseconds(200))
            #expect(try server.requests().count == count)
        }

        @Test func pauseAndCancelDuringTheMergeEndTheTool() async throws {
            try await fixture.dash("g", .number)
            let folder = try TemporaryDirectory()
            let (tool, pid) = try hangingTool(folder)
            let harness = try Harness(server.url("g.mpd"), tools: tool)
            let (paused, first) = try await runUntilMerging(harness, pid: pid) { await harness.downloader.pause(harness.job.id) }
            #expect(paused.paused != nil)
            #expect(kill(first, 0) != 0, "the tool is still running")
            #expect(harness.hasWork && harness.outputs.isEmpty)

            try FileManager.default.removeItem(at: pid)
            let again = try harness.relaunch()
            let requests = try server.requests().count
            let (_, second) = try await runUntilMerging(again, pid: pid) { await again.downloader.cancel(again.job.id, deleteWorkingFiles: true) }
            #expect(kill(second, 0) != 0, "the tool is still running")
            await again.downloader.cancel(again.job.id, deleteWorkingFiles: true)
            #expect(!again.hasWork && again.outputs.isEmpty)
            #expect(try server.requests().count == requests)
        }

        @Test func completePiecesOfTwoPeriodsAreMergedWithoutTheServer() async throws {
            try await fixture.dash("p", .number, seconds: 3)
            try server.write("two.mpd", Fixture.mpd("<Period duration=\"PT3S\">\(Fixture.numbered("p"))</Period><Period>\(Fixture.numbered("p"))</Period>"))
            let harness = try Harness(server.url("two.mpd"), tools: FixedTool(path: "/usr/bin/false"))
            guard case .mergeFailed = await harness.run().failure else { Issue.record("expected a failed merge"); return }
            #expect(harness.hasWork && harness.outputs.isEmpty)
            let requests = try server.requests().count
            let again = try harness.relaunch(tools: ToolLocator())
            _ = try await check(await again.run(), again)
            #expect(try server.requests().count == requests)
        }
    }
}
