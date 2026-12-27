import Foundation
@testable import MacDMMedia
import MacDMModels
import MacDMTestSupport
import Synchronization
import Testing

@Suite struct DefaultsTests {
    private func choice(_ options: [VideoOption], _ height: Int = 0) -> String? { MediaDefaults.video(options, maximumHeight: height)?.id }

    @Test func videoRules() {
        let options = [
            VideoOption(id: "a", height: 1080, bitrate: 5, codecs: ["hvc1.1"]), VideoOption(id: "b", height: 1080, bitrate: 5, codecs: ["avc1.64"]),
            VideoOption(id: "c", height: 1080, bitrate: 4, codecs: ["avc1.64"]), VideoOption(id: "d", height: 2160, bitrate: 1, codecs: ["av01.0"]),
            VideoOption(id: "e", height: 720, bitrate: 9), VideoOption(id: "f"),
        ]
        #expect(choice(options) == "d")
        #expect(choice(options, 1080) == "b")
        #expect(choice(options, 1079) == "e")
        // Nothing is low enough: the lowest there is.
        #expect(choice(options, 480) == "e")
        #expect(choice([VideoOption(id: "x"), VideoOption(id: "y")]) == "x")
        #expect(choice([VideoOption(id: "x")], 720) == "x")
        #expect(choice([VideoOption(id: "o", height: 1, bitrate: 1, codecs: ["vp09"]), VideoOption(id: "p", height: 1, bitrate: 1, codecs: ["hev1.1"])]) == "p")
    }

    @Test func dashSoundFollowsTheSystemLanguage() {
        let manifest = MediaManifest(kind: .dash, audioOptions: [
            AudioOption(id: "en", language: "en", bitrate: 100), AudioOption(id: "sw-lo", language: "sw", bitrate: 50), AudioOption(id: "sw-hi", language: "sw-KE", bitrate: 90),
        ])
        #expect(MediaDefaults.selection(for: manifest, settings: Settings(), locale: Locale(identifier: "sw_KE")).audioIDs == ["sw-hi"])
        #expect(MediaDefaults.selection(for: manifest, settings: Settings(), locale: Locale(identifier: "ja_JP")).audioIDs == ["en"])
    }

    @Test func containerAndNoSubtitles() {
        var settings = Settings()
        settings.mediaContainer = .mkv
        let manifest = MediaManifest(kind: .hls, videoOptions: [VideoOption(id: "v")], subtitleOptions: [SubtitleOption(id: "s")])
        #expect(MediaDefaults.selection(for: manifest, settings: settings) == MediaSelection(videoID: "v", container: .mkv))
        #expect(manifest.estimatedBytes(for: MediaSelection(videoID: "v")) == nil)
    }
}

@Suite struct IDTests {
    @Test func idsAreSafeFolderNames() {
        var taken = Set<String>()
        let ids = ["../../etc", "English", "english", "Ünï\0cödé/…", "", String(repeating: "x", count: 500), "-_-"].map { MediaID.make($0, taken: &taken) }
        #expect(ids.allSatisfy(MediaID.isValid))
        #expect(Set(ids).count == ids.count)
        #expect(ids[1] == "english" && ids[2] == "english-2")
        #expect(!MediaID.isValid("a/b") && !MediaID.isValid("..") && !MediaID.isValid(""))
    }
}

@Suite struct WebVTTTests {
    @Test func piecesAreJoinedOnTheStreamsTime() {
        var joiner = WebVTTJoiner()
        let isAdded1 = joiner.add(Data("WEBVTT\r\nX-TIMESTAMP-MAP=MPEGTS:8589934000,LOCAL:00:00:00.000\r\n\r\nSTYLE\r\n::cue { }\r\n\r\n1\r\n00:01.000 --> 00:02.000 align:start\r\nHi <b>you</b>\r\nline\r\n".utf8))
        #expect(isAdded1)
        // The clock has started over, and the piece counts from its own beginning.
        let isAdded2 = joiner.add(Data("WEBVTT\nX-TIMESTAMP-MAP=LOCAL:00:00:00.000,MPEGTS:\(8_589_934_000 + 900_000 - 8_589_934_592)\n\n00:00:00.500 --> 00:00:01.000\nlater\n\nNOTE x\n\nbroken --> cue\nx\n".utf8))
        #expect(isAdded2)
        #expect(joiner.text == "WEBVTT\n\nSTYLE\n::cue { }\n\n00:00:01.000 --> 00:00:02.000 align:start\nHi <b>you</b>\nline\n\n00:00:10.500 --> 00:00:11.000\nlater\n")
    }

    @Test func otherFormatsAreRefused() {
        var joiner = WebVTTJoiner()
        let isAdded3 = joiner.add(Data("<tt xmlns='http://www.w3.org/ns/ttml'/>".utf8))
        #expect(!isAdded3)
        let isAdded4 = joiner.add(Data([0, 1, 2, 255]))
        #expect(!isAdded4)
        #expect(WebVTTJoiner.time("99999999999:00.000") == nil)
        #expect(WebVTTJoiner.time("01:02:03.004") == 3_723_004)
    }
}

@Suite struct PieceBookTests {
    private func plan() -> MediaPlan {
        func track(_ id: String, _ kind: MediaTrackKind, _ count: Int, bitrate: Int?) -> TrackPlan {
            TrackPlan(id: id, kind: kind, mediaSequence: 0, pieces: (0..<count).map {
                PiecePlan(url: URL(string: "http://h/\(id)/\($0)")!, file: "\($0).ts", duration: 1)
            }, assembly: .playlist(""), bitrate: bitrate)
        }
        return MediaPlan(tracks: [track("v", .video, 4, bitrate: 8000), track("a", .audio, 2, bitrate: nil)], duration: 4)
    }

    @Test func totalsMoveFromEstimateToFact() throws {
        var book = PieceBook(plan: plan(), sizes: [[nil, nil, nil, nil], [nil, nil]])
        #expect(book.total == Int64(36_000))
        // Both tracks advance together.
        let claims = [book.claim(), book.claim()]
        let first = try #require(claims[0]), second = try #require(claims[1])
        #expect(Set([first.track, second.track]) == [0, 1])
        book.finish(first, size: 100)
        book.finish(second, size: 10)
        #expect(book.received == 110)
        #expect(book.total == Int64(420))
        while let next = book.claim() { book.finish(next, size: 50) }
        #expect(book.isComplete && !book.hasWaiting)
        #expect(book.total == book.received)
        #expect(book.received == 110 + 4 * 50)
        #expect(book.snapshots(partial: [:]).count == 1)
    }

    @Test func aPieceGivenBackIsClaimedAgain() throws {
        var book = PieceBook(plan: plan(), sizes: [[5, nil, nil, 7], [1, 1]])
        #expect(book.remaining == 2 && book.received == 14)
        let claimed = book.claim()
        let piece = try #require(claimed)
        _ = book.claim()
        let none = book.claim()
        #expect(none == nil)
        let faults = [book.fault(piece), book.fault(piece)]
        #expect(faults == [1, 2])
        book.giveBack(piece)
        let again = book.claim()
        #expect(again == piece)
        let snapshot = book.snapshots(partial: [piece: 3])
        #expect(snapshot.map(\.state) == [.complete, .active, .active, .complete])
        #expect(snapshot[1].cursor - snapshot[1].start == 3)
        for (a, b) in zip(snapshot, snapshot.dropFirst()) { #expect(a.end == b.start) }
        #expect(snapshot.last?.end == book.total)
    }

    @Test func renewingNeedsTheSamePieces() {
        var book = PieceBook(plan: plan(), sizes: [[nil, nil, nil, nil], [nil, nil]])
        var other = plan()
        other.tracks[0].mediaSequence = 1
        let isRenewed5 = book.renew(other)
        #expect(!isRenewed5)
        other = plan()
        other.tracks[0].pieces.removeLast()
        let isRenewed6 = book.renew(other)
        #expect(!isRenewed6)
        other = plan()
        other.tracks[0].pieces[0].url = URL(string: "http://h/new")!
        let isRenewed7 = book.renew(other)
        #expect(isRenewed7)
        #expect(book.piece(.init(track: 0, piece: 0)).url.path() == "/new")
    }
}

@Suite struct WorkingDirectoryTests {
    @Test func statesThatLeadOutsideAreRefused() throws {
        let folder = try TemporaryDirectory()
        let id = UUID()
        let work = WorkingDirectory(paths: folder.paths, job: id)
        #expect(try work.loadState(for: id) == nil)
        try work.create()
        func state(_ track: String, _ file: String, job: UUID? = nil) -> MediaResumeState {
            MediaResumeState(jobID: job ?? id, selection: MediaSelection(), tracks: [MediaTrackState(id: track, kind: .audio, pieces: [MediaPieceState(file: file)])])
        }
        try work.save(state("en", "00000.ts"))
        #expect(try work.loadState(for: id)?.tracks.first?.id == "en")
        for bad in [state("../x", "0.ts"), state("en", "../0.ts"), state("en", "/etc/passwd"), state("en", ".x"), state("en", "0.ts", job: UUID())] {
            try work.save(bad)
            #expect { _ = try work.loadState(for: id) } throws: { if case .resumeDataInvalid = $0 as? EngineError { true } else { false } }
        }
        try Data("{".utf8).write(to: work.file("state.json"))
        #expect(throws: EngineError.self) { try work.loadState(for: id) }
    }

    @Test func onlyItsOwnOutputIsDeleted() throws {
        let folder = try TemporaryDirectory()
        let other = folder.url.appending(path: "holiday.mp4").path(percentEncoded: false)
        try Data("x".utf8).write(to: URL(filePath: other))
        WorkingDirectory.deleteOutput(other)
        #expect(WorkingDirectory.size(other) == 1)
        let path = folder.url.path(percentEncoded: false)
        // A name that is taken gets a number and nothing is overwritten.
        let first = try OutputFile.create(for: "a:b/c.mp4", container: .mp4, in: path)
        let second = try OutputFile.create(for: "a:b/c.mp4", container: .mp4, in: path)
        #expect((first as NSString).lastPathComponent == "a-b-c.macdmpart.mp4")
        #expect((second as NSString).lastPathComponent == "a-b-c (1).macdmpart.mp4")
        #expect(try OutputFile.create(for: String(repeating: "é", count: 300), container: .mkv, in: path).hasSuffix(".macdmpart.mkv"))
        WorkingDirectory.deleteOutput(first)
        #expect(WorkingDirectory.size(first) == nil)
    }
}

@Suite struct ToolProcessTests {
    private func script(_ text: String, _ folder: TemporaryDirectory) throws -> String {
        let file = folder.url.appending(path: "tool")
        try Data("#!/bin/sh\n\(text)\n".utf8).write(to: file)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: file.path(percentEncoded: false))
        return file.path(percentEncoded: false)
    }

    @Test func argumentsEnvironmentAndInput() async throws {
        let folder = try TemporaryDirectory()
        let tool = try script("for a in \"$@\"; do echo \"arg:$a\"; done; /usr/bin/env | sed 's/=.*//' | sed 's/^/env:/'; echo \"pwd:$(pwd -P)\"; cat; exit 3", folder)
        let lines = Mutex<[String]>([])
        let arguments = ["$(touch pwned)", "a b", "; ls", "`id`"]
        let result = try await ToolProcess.run(tool, arguments, in: folder.url) { line in lines.withLock { $0.append(line) } }
        let output = lines.withLock { $0 }
        #expect(result.status == 3)
        #expect(output.filter { $0.hasPrefix("arg:") } == arguments.map { "arg:\($0)" })
        // The shell adds the last three by itself.
        #expect(Set(output.filter { $0.hasPrefix("env:") }.map { $0.dropFirst(4) }).subtracting(["PWD", "SHLVL", "_"]) == ["PATH", "HOME"])
        #expect(output.contains { $0.hasPrefix("pwd:") && $0.hasSuffix("/" + folder.url.lastPathComponent) })
        #expect(!FileManager.default.fileExists(atPath: folder.url.appending(path: "pwned").path(percentEncoded: false)))
    }

    @Test func onlyTheLastLinesOfErrorsAreKept() async throws {
        let folder = try TemporaryDirectory()
        let tool = try script("i=0; while [ $i -lt 3000 ]; do echo \"line $i\" >&2; i=$((i+1)); done; exit 1", folder)
        let result = try await ToolProcess.run(tool, [], in: folder.url) { _ in }
        #expect(result.errors == (2980..<3000).map { "line \($0)" })
        await #expect(throws: (any Error).self) { try await ToolProcess.run("/nonexistent", [], in: folder.url) { _ in } }
    }

    @Test func cancellingEndsAToolThatIgnoresTheRequest() async throws {
        let folder = try TemporaryDirectory()
        let tool = try script("trap '' TERM; echo $$; while :; do sleep 0.05; done", folder)
        let (lines, continuation) = AsyncStream<String>.makeStream()
        let task = Task { try await ToolProcess.run(tool, [], in: folder.url) { continuation.yield($0) } }
        var pid: pid_t?
        for await line in lines { pid = pid_t(line); break }
        task.cancel()
        #expect(try await task.value.status == -SIGKILL)
        #expect(kill(try #require(pid), 0) != 0)
    }
}

@Suite struct MergerArgumentsTests {
    @Test func namesStayArguments() {
        let recipe = MergeRecipe(tracks: [
            .init(id: "v", kind: .video, input: "video.m3u8", isPlaylist: true, codecs: ["avc1.64", "mp4a.40.2"], carriesAudio: false),
            .init(id: "e", kind: .audio, input: "audio-e.m3u8", isPlaylist: true, codecs: [], language: "en-GB", carriesAudio: false),
            .init(id: "s", kind: .subtitle, input: "subs-s.vtt", isPlaylist: false, codecs: [], language: "\"; rm", carriesAudio: false),
        ], container: .mp4, duration: 1)
        let output = "/x/-y; rm -rf 'z'.macdmpart.mp4"
        let arguments = Merger.arguments(recipe, container: .mp4, output: output)
        #expect(arguments == ["-hide_banner", "-nostdin", "-nostats", "-loglevel", "warning", "-y",
                              "-protocol_whitelist", "file,crypto", "-format_whitelist", Merger.formats, "-allowed_extensions", "ALL", "-f", "hls", "-i", "video.m3u8",
                              "-protocol_whitelist", "file,crypto", "-format_whitelist", Merger.formats, "-allowed_extensions", "ALL", "-f", "hls", "-i", "audio-e.m3u8",
                              "-protocol_whitelist", "file,crypto", "-format_whitelist", Merger.formats, "-i", "subs-s.vtt",
                              "-map", "0:v:0", "-map", "1:a:0", "-metadata:s:a:0", "language=eng", "-map", "2:s:0",
                              "-c", "copy", "-c:s", "mov_text", "-bsf:a", "aac_adtstoasc", "-movflags", "+faststart", "-f", "mp4",
                              "-progress", "pipe:1", output])
        #expect(Merger.arguments(recipe, container: .mkv, output: output).suffix(5) == ["-f", "matroska", "-progress", "pipe:1", output])
    }

    @Test func concatenationKeepsTheOrder() throws {
        let folder = try TemporaryDirectory()
        let files = (0..<3).map { folder.url.appending(path: "\($0)") }
        for (index, file) in files.enumerated() { try Data("part\(index)".utf8).write(to: file) }
        let target = folder.url.appending(path: "all")
        try Assembly.concatenate(files, into: target)
        #expect(try String(contentsOf: target, encoding: .utf8) == "part0part1part2")
    }
}
