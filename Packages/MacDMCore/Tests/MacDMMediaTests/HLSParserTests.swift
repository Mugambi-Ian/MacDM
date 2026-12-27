import Foundation
@testable import MacDMMedia
import MacDMModels
import MacDMTestSupport
import Testing

private let base = URL(string: "https://media.example/show/one/index.m3u8?token=1")!

private func parse(_ text: String, url: URL = base) throws -> HLSPlaylist {
    try HLSPlaylist.parse(ManifestDocument(url: url, data: Data(text.utf8)))
}

private func media(_ text: String) throws -> HLSMedia {
    guard case .media(let media) = try parse(text) else { throw EngineError.manifestInvalid("not media") }
    return media
}

/// Playlists by address, without a server.
private struct Library: ManifestLoading {
    var texts: [String: String]
    func load(_ url: URL) async throws -> ManifestDocument {
        guard let text = texts[url.lastPathComponent] else { throw EngineError.httpStatus(404, host: "media.example") }
        return ManifestDocument(url: url, data: Data(text.utf8))
    }
    func document(_ name: String) async throws -> ManifestDocument { try await load(URL(string: name, relativeTo: base)!.absoluteURL) }
}

@Suite struct HLSParserTests {
    @Test func attributesWithQuotesAndCommas() {
        let text = #"EXT="a,b=c",N=5,EMPTY="",LAST=x y ,N=6"#
        guard case .master(let master) = try? parse("#EXTM3U\n#EXT-X-STREAM-INF:BANDWIDTH=10,CODECS=\"avc1.1, mp4a.2\",\(text)\nv.m3u8\n") else { Issue.record("no master"); return }
        #expect(master.variants[0].codecs == ["avc1.1", "mp4a.2"])
        #expect(master.variants[0].bandwidth == 10)
        #expect(master.variants[0].url.absoluteString == "https://media.example/show/one/v.m3u8")
    }

    @Test func mediaPlaylistDetails() throws {
        let playlist = try media("""
            \u{FEFF}#EXTM3U\r
            #EXT-X-TARGETDURATION:10\r
            #EXT-X-MEDIA-SEQUENCE:7\r
            #EXT-X-MAP:URI="init.mp4",BYTERANGE="100@20"\r
            #EXTINF:9.5,title, with comma\r
            #EXT-X-BYTERANGE:50@120\r
            ../a.mp4\r
            #EXTINF:4\r
            #EXT-X-BYTERANGE:60\r
            ../a.mp4\r
            #EXT-X-DISCONTINUITY\r
            #EXT-X-KEY:METHOD=AES-128,URI="/k",IV=0xAB\r
            # comment\r
            #EXTINF:1,\r
            //cdn.example/b.mp4?x=1\r
            #EXT-X-KEY:METHOD=NONE\r
            #EXTINF:1,\r
            #EXT-X-GAP\r
            gone.mp4\r
            #EXTINF:1,\r
            c.mp4\r
            #EXT-X-ENDLIST
            """)
        #expect(playlist.segments.map(\.range) == [120..<170, 170..<230, nil, nil])
        #expect(playlist.segments.map(\.sequence) == [7, 8, 9, 11])
        #expect(playlist.segments.map(\.isDiscontinuity) == [false, false, true, false])
        #expect(playlist.segments[0].url.absoluteString == "https://media.example/show/a.mp4")
        #expect(playlist.segments[2].url.absoluteString == "https://cdn.example/b.mp4?x=1")
        #expect(playlist.segments[2].key == HLSKey(url: URL(string: "https://media.example/k")!, iv: String(repeating: "0", count: 30) + "ab"))
        #expect(playlist.segments[3].key == nil)
        #expect(playlist.segments[0].map?.range == 20..<120)
        #expect(playlist.isEnded && playlist.gaps == 1)
        #expect(abs(playlist.duration - 16.5) < 0.001)
    }

    @Test(arguments: [
        "", "hello", "<MPD/>",
        "#EXTM3U\n#EXTINF:abc,\na.ts\n",
        "#EXTM3U\n#EXTINF:-1,\na.ts\n",
        "#EXTM3U\n#EXTINF:nan,\na.ts\n",
        "#EXTM3U\n#EXTINF:1e300,\na.ts\n",
        "#EXTM3U\n#EXTINF:1,\nfile:///etc/passwd\n",
        "#EXTM3U\n#EXTINF:1,\ndata:text/plain,x\n",
        "#EXTM3U\n#EXTINF:1,\nftp://host/a.ts\n",
        "#EXTM3U\n#EXT-X-MAP:URI=\"file:///etc/passwd\"\n#EXTINF:1,\na.ts\n",
        "#EXTM3U\n#EXT-X-STREAM-INF:BANDWIDTH=1\nfile:///etc/passwd\n",
        "#EXTM3U\n#EXTINF:1,\n#EXT-X-BYTERANGE:5\na.ts\n",
        "#EXTM3U\n#EXTINF:1,\n#EXT-X-BYTERANGE:0@5\na.ts\n",
        "#EXTM3U\n#EXTINF:1,\n#EXT-X-BYTERANGE:9223372036854775807@9223372036854775807\na.ts\n",
        "#EXTM3U\n#EXTINF:1,\n#EXT-X-BYTERANGE:5@-5\na.ts\n",
        "#EXTM3U\n#EXT-X-MEDIA-SEQUENCE:99999999999999999999\n#EXTINF:1,\na.ts\n",
        "#EXTM3U\n#EXT-X-KEY:METHOD=AES-128,URI=\"k\",IV=0xzz\n#EXTINF:1,\na.ts\n",
        "#EXTM3U\n#EXT-X-KEY:METHOD=AES-128\n#EXTINF:1,\na.ts\n",
        "#EXTM3U\n#EXT-X-DEFINE:NAME=\"a\",VALUE=\"b\"\n#EXTINF:1,\n{$a}.ts\n",
        "#EXTM3U\n#EXT-X-STREAM-INF:BANDWIDTH=1\nv.m3u8\n#EXTINF:1,\na.ts\n",
        "#EXTM3U\n#EXT-X-MEDIA:TYPE=AUDIO,GROUP-ID=\"a\",NAME=\"x\"\n",
    ]) func invalidPlaylists(text: String) {
        #expect { _ = try parse(text) } throws: { if case .manifestInvalid = $0 as? EngineError { true } else { false } }
    }

    @Test func limits() throws {
        let line = "#EXTINF:1,\na.ts\n"
        #expect(try media("#EXTM3U\n" + String(repeating: line, count: MediaLimits.pieces)).segments.count == MediaLimits.pieces)
        #expect(throws: EngineError.self) { try media("#EXTM3U\n" + String(repeating: line, count: MediaLimits.pieces + 1)) }
        #expect(throws: EngineError.self) { try parse("#EXTM3U\n" + String(repeating: "#EXT-X-STREAM-INF:BANDWIDTH=1\nv\n", count: MediaLimits.options + 1)) }
        #expect(throws: EngineError.self) { try parse("#EXTM3U\n" + String(repeating: "#", count: MediaLimits.manifestBytes)) }
        #expect(throws: EngineError.self) { try parse("#EXTM3U\n#EXTINF:1,\n" + String(repeating: "a", count: MediaLimits.addressLength + 1)) }
        #expect(throws: EngineError.self) { try media("#EXTM3U\n" + String(repeating: "#EXTINF:86400,\na\n", count: 8)) }
    }

    @Test func onlyOneLevelOfVariants() async throws {
        let library = Library(texts: ["m.m3u8": "#EXTM3U\n#EXT-X-STREAM-INF:BANDWIDTH=1\nm.m3u8\n"])
        await #expect(throws: EngineError.manifestInvalid("a variant that lists variants")) {
            try await HLSFormat.inspect(try await library.document("m.m3u8"), settings: Settings(), loader: library)
        }
    }

    // MARK: Plans

    private static let ended = "#EXT-X-ENDLIST\n"

    @Test func localPlaylistNamesLocalFilesOnly() async throws {
        let text = """
            #EXTM3U
            #EXT-X-MEDIA-SEQUENCE:3
            #EXT-X-KEY:METHOD=AES-128,URI="https://keys.example/../../a?b"
            #EXT-X-MAP:URI="../../../init"
            #EXTINF:2,
            ../../../../etc/passwd
            #EXT-X-DISCONTINUITY
            #EXTINF:2.5,
            a.sh;rm%20-rf
            #EXT-X-KEY:METHOD=AES-128,URI="https://keys.example/2",IV=0x01
            #EXT-X-MAP:URI="init2"
            #EXTINF:2,
            b.m4s
            #EXT-X-ENDLIST
            """
        let library = Library(texts: ["x.m3u8": text])
        let plan = try await HLSFormat.plan(try await library.document("x.m3u8"), selection: MediaSelection(), loader: library)
        let track = try #require(plan.tracks.first)
        #expect(track.pieces.map(\.file) == ["init.mp4", "00000.m4s", "00001.m4s", "init-1.mp4", "00002.m4s"])
        #expect(track.pieces.allSatisfy { WorkingDirectory.isSafeName($0.file) })
        #expect(plan.keys.map(\.file) == ["0.key", "1.key"])
        #expect(track.assembly == .playlist("""
            #EXTM3U
            #EXT-X-VERSION:7
            #EXT-X-TARGETDURATION:3
            #EXT-X-MEDIA-SEQUENCE:3
            #EXT-X-PLAYLIST-TYPE:VOD
            #EXT-X-KEY:METHOD=AES-128,URI="keys/0.key",IV=0x00000000000000000000000000000003
            #EXT-X-MAP:URI="video/init.mp4"
            #EXTINF:2.000000,
            video/00000.m4s
            #EXT-X-DISCONTINUITY
            #EXT-X-KEY:METHOD=AES-128,URI="keys/0.key",IV=0x00000000000000000000000000000004
            #EXTINF:2.500000,
            video/00001.m4s
            #EXT-X-KEY:METHOD=AES-128,URI="keys/1.key",IV=0x00000000000000000000000000000001
            #EXT-X-MAP:URI="video/init-1.mp4"
            #EXTINF:2.000000,
            video/00002.m4s
            #EXT-X-ENDLIST

            """))
    }

    @Test func soundFollowsTheVariantsGroup() async throws {
        let piece = "#EXTM3U\n#EXTINF:2,\na.ts\n" + Self.ended
        let library = Library(texts: [
            "m.m3u8": """
                #EXTM3U
                #EXT-X-MEDIA:TYPE=AUDIO,GROUP-ID="lo",NAME="English",LANGUAGE="en",DEFAULT=YES,URI="lo-en.m3u8"
                #EXT-X-MEDIA:TYPE=AUDIO,GROUP-ID="lo",NAME="Deutsch",LANGUAGE="de",URI="lo-de.m3u8"
                #EXT-X-MEDIA:TYPE=AUDIO,GROUP-ID="hi",NAME="English",LANGUAGE="en",DEFAULT=YES,URI="hi-en.m3u8"
                #EXT-X-MEDIA:TYPE=AUDIO,GROUP-ID="hi",NAME="Deutsch",LANGUAGE="de",URI="hi-de.m3u8"
                #EXT-X-MEDIA:TYPE=AUDIO,GROUP-ID="unused",NAME="Other",URI="other.m3u8"
                #EXT-X-STREAM-INF:BANDWIDTH=100,RESOLUTION=640x360,AUDIO="lo"
                a.m3u8
                #EXT-X-STREAM-INF:BANDWIDTH=200,RESOLUTION=1280x720,AUDIO="hi"
                b.m3u8
                #EXT-X-STREAM-INF:BANDWIDTH=200,RESOLUTION=1280x720,AUDIO="hi"
                backup.m3u8
                #EXT-X-STREAM-INF:BANDWIDTH=50,CODECS="mp4a.40.2",AUDIO="lo"
                sound.m3u8
                """,
            "a.m3u8": piece, "b.m3u8": piece, "lo-en.m3u8": piece, "lo-de.m3u8": piece, "hi-en.m3u8": piece,
            "hi-de.m3u8": piece.replacingOccurrences(of: "a.ts", with: "german.aac"),
        ])
        let document = try await library.document("m.m3u8")
        let manifest = try await HLSFormat.inspect(document, settings: Settings(), loader: library)
        #expect(manifest.videoOptions.map(\.id) == ["360p-100", "720p-200"])
        #expect(manifest.audioOptions.map(\.id) == ["en-english", "de-deutsch"])
        #expect(manifest.title == "one")
        #expect(MediaDefaults.selection(for: manifest, settings: Settings()) == MediaSelection(videoID: "720p-200", audioIDs: ["en-english"]))
        let plan = try await HLSFormat.plan(document, selection: MediaSelection(videoID: "720p-200", audioIDs: ["de-deutsch"]), loader: library)
        #expect(plan.tracks.map(\.folder) == ["video", "audio-de-deutsch"])
        #expect(plan.tracks[1].pieces[0].url.lastPathComponent == "german.aac")
        #expect(plan.tracks[1].pieces[0].file == "00000.aac")
        await #expect(throws: EngineError.manifestChanged) {
            try await HLSFormat.plan(document, selection: MediaSelection(videoID: "1080p-1"), loader: library)
        }
    }

    @Test func soundInsideTheVideoAndSoundOnly() async throws {
        let piece = "#EXTM3U\n#EXTINF:2,\na.ts\n" + Self.ended
        let library = Library(texts: [
            "m.m3u8": """
                #EXTM3U
                #EXT-X-MEDIA:TYPE=AUDIO,GROUP-ID="a",NAME="Main",DEFAULT=YES
                #EXT-X-MEDIA:TYPE=AUDIO,GROUP-ID="a",NAME="Commentary",URI="c.m3u8"
                #EXT-X-STREAM-INF:BANDWIDTH=100,RESOLUTION=640x360,AUDIO="a"
                v.m3u8
                """,
            "s.m3u8": "#EXTM3U\n#EXT-X-STREAM-INF:BANDWIDTH=64000,CODECS=\"mp4a.40.2\"\nv.m3u8\n#EXT-X-STREAM-INF:BANDWIDTH=128000,CODECS=\"mp4a.40.2\"\nc.m3u8\n",
            "v.m3u8": piece, "c.m3u8": piece,
        ])
        let document = try await library.document("m.m3u8")
        let main = try await HLSFormat.plan(document, selection: MediaSelection(videoID: "360p-100", audioIDs: ["main"]), loader: library)
        #expect(main.tracks.map(\.carriesAudio) == [true])
        let other = try await HLSFormat.plan(document, selection: MediaSelection(videoID: "360p-100", audioIDs: ["commentary"]), loader: library)
        #expect(other.tracks.map(\.carriesAudio) == [false, false])

        let sound = try await library.document("s.m3u8")
        let manifest = try await HLSFormat.inspect(sound, settings: Settings(), loader: library)
        #expect(manifest.videoOptions.isEmpty)
        let selection = MediaDefaults.selection(for: manifest, settings: Settings())
        #expect(selection == MediaSelection(videoID: nil, audioIDs: ["audio-128000"]))
        #expect(try await HLSFormat.plan(sound, selection: selection, loader: library).tracks.map(\.kind) == [.audio])
    }

    // MARK: Fuzz

    private struct Generator: RandomNumberGenerator {
        var state: UInt64
        mutating func next() -> UInt64 {
            state &+= 0x9E37_79B9_7F4A_7C15
            var z = state
            z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
            z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
            return z ^ (z >> 31)
        }
    }

    @Test func V16_mutatedPlaylists() async throws {
        let samples = [
            """
            #EXTM3U
            #EXT-X-MEDIA:TYPE=AUDIO,GROUP-ID="a",NAME="English",LANGUAGE="en",DEFAULT=YES,URI="en.m3u8",CHANNELS="2"
            #EXT-X-MEDIA:TYPE=SUBTITLES,GROUP-ID="s",NAME="English",LANGUAGE="en",URI="subs.m3u8"
            #EXT-X-SESSION-KEY:METHOD=AES-128,URI="k"
            #EXT-X-STREAM-INF:BANDWIDTH=300000,AVERAGE-BANDWIDTH=2,RESOLUTION=320x180,CODECS="avc1.42c01e,mp4a.40.2",AUDIO="a",SUBTITLES="s",FRAME-RATE=25
            v180.m3u8
            """,
            """
            #EXTM3U
            #EXT-X-VERSION:7
            #EXT-X-TARGETDURATION:2
            #EXT-X-MEDIA-SEQUENCE:9
            #EXT-X-MAP:URI="i.mp4",BYTERANGE="828@0"
            #EXT-X-KEY:METHOD=AES-128,URI="k",IV=0x000102030405060708090a0b0c0d0e0f
            #EXTINF:2.000000,
            #EXT-X-BYTERANGE:57355@828
            b.m4s
            #EXT-X-DISCONTINUITY
            #EXTINF:2.000000,
            #EXT-X-BYTERANGE:65534
            b.m4s
            #EXT-X-GAP
            #EXTINF:2,
            c.m4s
            #EXT-X-ENDLIST
            """,
        ].map { Array($0.utf8) }
        let scraps = ["\"", ",", "=", "\n", "@", "-", "0x", "9223372036854775807", "99999999999999999999", "#EXT-X-", "URI=", "skd://", "\0", "é", "//", "..", "nan", "#EXTINF:"].map { Array($0.utf8) }
        var random = Generator(state: 20_261_227)
        let clock = ContinuousClock()
        for round in 0..<5000 {
            var bytes = samples[round % 2]
            for _ in 0..<Int.random(in: 1...12, using: &random) {
                guard !bytes.isEmpty else { break }
                let place = Int.random(in: 0..<bytes.count, using: &random)
                switch Int.random(in: 0..<5, using: &random) {
                case 0: bytes[place] = UInt8.random(in: 0...255, using: &random)
                case 1: bytes.remove(at: place)
                case 2: bytes.insert(contentsOf: scraps.randomElement(using: &random) ?? [], at: place)
                case 3: bytes.removeSubrange(place..<min(bytes.count, place + Int.random(in: 1...40, using: &random)))
                default: bytes.insert(contentsOf: bytes[place..<min(bytes.count, place + Int.random(in: 1...80, using: &random))], at: place)
                }
            }
            let text = String(decoding: bytes, as: UTF8.self)
            let library = Library(texts: ["x": text])
            let document = ManifestDocument(url: base, data: Data(bytes))
            let start = clock.now
            if let manifest = try? await HLSFormat.inspect(document, settings: Settings(), loader: library) {
                #expect((manifest.videoOptions.map(\.id) + manifest.audioOptions.map(\.id) + manifest.subtitleOptions.map(\.id)).allSatisfy(MediaID.isValid))
            }
            if case .master(let master)? = try? HLSPlaylist.parse(document) {
                let catalogue = HLSCatalogue(master)
                #expect((catalogue.videos.map(\.option.id) + catalogue.audios.map(\.option.id) + catalogue.subtitles.map(\.option.id)).allSatisfy(MediaID.isValid))
            }
            if let plan = try? await HLSFormat.plan(document, selection: MediaSelection(), loader: library) {
                for piece in plan.tracks.flatMap(\.pieces) { #expect(piece.url.isWebURL && WorkingDirectory.isSafeName(piece.file)) }
            }
            #expect(clock.now - start < .seconds(1))
        }
    }
}
