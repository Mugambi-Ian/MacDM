import Foundation
@testable import MacDMMedia
import MacDMModels
import Testing

private let address = URL(string: "https://media.example/show/one/manifest.mpd?token=1")!

/// One picture track with this inside its `Representation`.
private func document(_ inside: String, period: String = "", mpd: String = "mediaPresentationDuration=\"PT10S\"", root: String = "") -> ManifestDocument {
    text("""
        <MPD xmlns="urn:mpeg:dash:schema:mpd:2011" type="static" \(mpd)>\(root)<Period \(period)>
        <AdaptationSet mimeType="video/mp4"><Representation id="v1" bandwidth="1000" width="640" height="360">\(inside)</Representation></AdaptationSet>
        </Period></MPD>
        """)
}

private func text(_ text: String) -> ManifestDocument { ManifestDocument(url: address, data: Data(text.utf8)) }

/// A server that knows the size of every file, or of none.
private struct Files: ManifestLoading {
    var facts: FileFacts?
    func load(_ url: URL) async throws -> ManifestDocument { throw EngineError.httpStatus(404, host: "media.example") }
    func facts(about url: URL) async throws -> FileFacts? { facts }
}

private func plan(_ document: ManifestDocument, _ selection: MediaSelection? = nil, facts: FileFacts? = nil) async throws -> MediaPlan {
    let manifest = try await DASHFormat.inspect(document, settings: Settings(), loader: Files())
    return try await DASHFormat.plan(document, selection: selection ?? MediaDefaults.selection(for: manifest, settings: Settings()), loader: Files(facts: facts))
}

/// What follows the folder of the manifest.
private func names(_ plan: MediaPlan, track: Int = 0) -> [String] {
    plan.tracks[track].pieces.map { $0.url.absoluteString.replacingOccurrences(of: "https://media.example/show/one/", with: "") }
}

private func isInvalid(_ error: any Error) -> Bool { if case .manifestInvalid = error as? EngineError { true } else { false } }

@Suite struct DASHParserTests {
    @Test func recognition() {
        for yes in ["<MPD/>", "\u{FEFF}<?xml version=\"1.0\"?>\n<!-- <x> --><MPD xmlns=\"a\">", "<dash:MPD>", "<!DOCTYPE MPD><MPD\n>"] {
            #expect(DASHFormat.recognises(text(yes)), "\(yes)")
        }
        #expect(DASHFormat.recognises(ManifestDocument(url: address, data: "<MPD/>".data(using: .utf16) ?? Data())))
        for no in ["", "<", "<html><MPD/></html>", "#EXTM3U\n", "MPD", "<!-- <MPD/>", "<MPDX/>", "<?xml"] { #expect(!DASHFormat.recognises(text(no)), "\(no)") }
        #expect(throws: EngineError.manifestInvalid("not a stream playlist")) { try ManifestFormats.format(of: text("<html/>")) }
    }

    @Test(arguments: [
        ("PT6.0S", 6), ("PT1H2M3.5S", 3723.5), ("P1DT1S", 86_401), ("P0Y0M0DT0H3M30S", 210), ("PT0S", 0), (" PT5S ", 5), ("P1W", 604_800),
        ("", nil), ("P", nil), ("PT", nil), ("5", nil), ("-PT5S", nil), ("PT5", nil), ("PT1.2.3S", nil), ("PTS", nil), ("PTT5S", nil), ("PT5X", nil), ("P5S", nil),
    ] as [(String, Double?)]) func durations(text: String, seconds: Double?) { #expect(MPD.seconds(text) == seconds) }

    // MARK: Templates

    @Test(arguments: [
        ("$RepresentationID$/$Number$.m4s", "a b/7.m4s"), ("$Number%05d$-$Time$-$Bandwidth%03d$", "00007-900-1000"), ("$$$Number%01d$$$x", "$7$x"),
        ("$Time%020d$", "00000000000000000900"), ("plain", "plain"),
    ]) func templates(text: String, expected: String) throws {
        #expect(try AddressTemplate(text).address(id: "a b", bandwidth: 1000, number: 7, time: 900) == expected)
    }

    @Test(arguments: ["$Number", "$Nummer$", "$Number%5d$", "$Number%05x$", "$Number%0999d$", "$RepresentationID%05d$", "$SubNumber$", "$Number%0-5d$", "$Number%s$"])
    func invalidTemplates(text: String) { #expect(throws: EngineError.self) { try AddressTemplate(text) } }

    @Test func numbersFromADuration() async throws {
        let plan = try await plan(document("<SegmentTemplate timescale=\"1000\" duration=\"4000\" startNumber=\"0\" initialization=\"$RepresentationID$/i.mp4\" media=\"$RepresentationID$/$Number$.m4s\"/>"))
        #expect(names(plan) == ["v1/i.mp4", "v1/0.m4s", "v1/1.m4s", "v1/2.m4s"])
        #expect(plan.tracks[0].pieces.map(\.duration) == [0, 4, 4, 2])
        #expect(plan.tracks[0].pieces.map(\.file) == ["init.mp4", "00000.mp4", "00001.mp4", "00002.mp4"])
        #expect(plan.tracks[0].pieces.allSatisfy { !$0.isOptional })
        #expect(plan.tracks[0].assembly == .concatenation(fileExtension: "mp4"))
        #expect(plan.duration == 10 && plan.container == nil && plan.warnings.isEmpty)
    }

    @Test(arguments: [("PT8S", 2, false), ("PT8.05S", 3, true), ("PT8.6S", 3, false), ("PT0.1S", 1, false), ("PT8.0000001S", 2, false)])
    func aShortRestMayNotExist(duration: String, count: Int, isOptional: Bool) async throws {
        let plan = try await plan(document("<SegmentTemplate duration=\"4\" media=\"$Number$\"/>", mpd: "mediaPresentationDuration=\"\(duration)\""))
        #expect(plan.tracks[0].pieces.count == count)
        #expect(plan.tracks[0].pieces.map(\.isOptional) == Array(repeating: false, count: count - 1) + [isOptional])
    }

    @Test(arguments: [
        ("<S t=\"5\" d=\"2\"/><S d=\"3\" r=\"2\"/><S t=\"100\" d=\"1\"/>", "5 7 10 13 100"),
        ("<S d=\"30\" r=\"-1\"/>", "0 30 60 90"), ("<S t=\"0\" d=\"20\" r=\"-1\"/><S t=\"60\" d=\"40\"/>", "0 20 40 60"),
        ("<S t=\"0\" d=\"100\" r=\"0\"/>", "0"),
    ]) func timelines(entries: String, times: String) async throws {
        let inside = "<SegmentTemplate timescale=\"10\" media=\"$Number$_$Time$\"><SegmentTimeline>\(entries)</SegmentTimeline></SegmentTemplate>"
        let expected = times.split(separator: " ").enumerated().map { "\($0 + 1)_\($1)" }
        #expect(try await names(plan(document(inside))) == expected)
    }

    @Test func repeatsEndWithThePeriodOnTheMediasClock() async throws {
        let inside = "<SegmentTemplate timescale=\"10\" presentationTimeOffset=\"1000\" media=\"$Time$\"><SegmentTimeline><S t=\"1000\" d=\"40\" r=\"-1\"/></SegmentTimeline></SegmentTemplate>"
        #expect(try await names(plan(document(inside))) == ["1000", "1040", "1080"])
    }

    @Test func templatesAreInherited() async throws {
        let plan = try await plan(text("""
            <MPD type="static" mediaPresentationDuration="PT4S"><Period><SegmentTemplate timescale="2" startNumber="5"/>
            <AdaptationSet mimeType="video/mp4" codecs="avc1.1" width="320" height="180"><SegmentTemplate duration="4" media="$RepresentationID$-$Number$" initialization="set"/>
            <Representation id="v"><SegmentTemplate initialization="own" endNumber="5"/></Representation></AdaptationSet></Period></MPD>
            """))
        #expect(names(plan) == ["own", "v-5"])
        #expect(plan.tracks[0].codecs == ["avc1.1"])
    }

    // MARK: Lists, single files, addresses

    @Test func listsAndRanges() async throws {
        let plan = try await plan(document("""
            <BaseURL>film.mp4</BaseURL><SegmentList duration="6"><Initialization range="0-99"/>
            <SegmentURL mediaRange="100-199"/><SegmentURL media="other.mp4" mediaRange="5-5"/></SegmentList>
            """))
        #expect(names(plan) == ["film.mp4", "film.mp4", "other.mp4"])
        #expect(plan.tracks[0].pieces.map(\.range) == [0..<100, 100..<200, 5..<6])
        #expect(plan.tracks[0].pieces.map(\.duration) == [0, 6, 4])
    }

    @Test func singleFiles() async throws {
        let document = document("<BaseURL>film.mp4</BaseURL><SegmentBase indexRange=\"100-200\"><Initialization range=\"0-99\"/></SegmentBase>")
        let size = DASHFormat.chunkBytes * 2 + 7
        let known = try await plan(document, facts: FileFacts(size: size, validator: "a"))
        #expect(known.tracks[0].pieces.map(\.range) == [0..<4_194_304, 4_194_304..<8_388_608, 8_388_608..<size])
        let other = try await plan(document, facts: FileFacts(size: size, validator: "b"))
        #expect(known.tracks[0].mediaSequence != other.tracks[0].mediaSequence)
        #expect(try await plan(document).tracks[0].pieces.map(\.range) == [nil])
        // The beginning in a file of its own.
        let apart = try await plan(self.apart, facts: FileFacts(size: 5))
        #expect(names(apart) == ["head.mp4", "film.mp4"])

        #expect(try DASHFormat.chunks(1 << 40).count <= 5001)
        #expect(throws: EngineError.self) { try DASHFormat.chunks(.max) }
        #expect(throws: EngineError.self) { try DASHFormat.chunks(0) }
    }

    private var apart: ManifestDocument { document("<BaseURL>film.mp4</BaseURL><SegmentBase><Initialization sourceURL=\"head.mp4\"/></SegmentBase>") }

    @Test func baseAddressesAtEveryLevel() async throws {
        let plan = try await plan(text("""
            <MPD type="static" mediaPresentationDuration="PT1S"><BaseURL>ftp://no.example/</BaseURL><BaseURL> //cdn.example/a/ </BaseURL><BaseURL>https://backup.example/</BaseURL>
            <Period><BaseURL>p/</BaseURL><AdaptationSet mimeType="video/mp4"><BaseURL>../s/</BaseURL>
            <Representation id="v"><BaseURL>r/</BaseURL><SegmentTemplate media="x?a=1&amp;b=$Number$" duration="1"/></Representation>
            <Representation id="w"><BaseURL>/root/</BaseURL><SegmentTemplate media="y" duration="1"/></Representation></AdaptationSet></Period></MPD>
            """), MediaSelection(videoID: "video"))
        #expect(plan.tracks[0].pieces[0].url.absoluteString == "https://cdn.example/a/s/r/x?a=1&b=1")
    }

    @Test func piecesNeverNameLocalFiles() async throws {
        let plan = try await plan(document("<SegmentTemplate duration=\"5\" initialization=\"../../../../etc/passwd\" media=\"..%2F..%2F$Number$;rm -rf\"/>"))
        #expect(plan.tracks[0].pieces.allSatisfy { WorkingDirectory.isSafeName($0.file) && $0.url.isWebURL && $0.url.host() == "media.example" })
        #expect(plan.tracks.allSatisfy { MediaID.isValid($0.id) })
    }

    // MARK: Refusals

    @Test(arguments: [
        "<SegmentTemplate duration=\"1\"/>", "<SegmentTemplate media=\"$Number$\" duration=\"0\"/>", "<SegmentTemplate media=\"$Number$\" duration=\"x\"/>",
        "<SegmentTemplate media=\"$Number$\" duration=\"1\" timescale=\"0\"/>", "<SegmentTemplate media=\"$Number$\" duration=\"1\" timescale=\"99999999999999999999\"/>",
        "<SegmentTemplate media=\"$Number$\" duration=\"1\" timescale=\"100000\"/>", "<SegmentTemplate media=\"$Number$\" duration=\"1\" startNumber=\"-1\"/>",
        "<SegmentTemplate media=\"$Number$\" duration=\"1\" initialization=\"$Number$\"/>", "<SegmentTemplate media=\"file:///etc/passwd\" duration=\"1\"/>",
        "<SegmentTemplate media=\"$Number$\" duration=\"1\" initialization=\"data:,x\"/>", "<BaseURL>file:///etc/</BaseURL><SegmentTemplate media=\"$Number$\" duration=\"1\"/>",
        "<SegmentTemplate media=\"$Time$\"><SegmentTimeline/></SegmentTemplate>", "<SegmentTemplate media=\"$Time$\"><SegmentTimeline><S t=\"0\"/></SegmentTimeline></SegmentTemplate>",
        "<SegmentTemplate media=\"$Time$\"><SegmentTimeline><S d=\"0\"/></SegmentTimeline></SegmentTemplate>",
        "<SegmentTemplate media=\"$Time$\"><SegmentTimeline><S d=\"1\" r=\"9223372036854775807\"/></SegmentTimeline></SegmentTemplate>",
        "<SegmentTemplate media=\"$Time$\"><SegmentTimeline><S t=\"4611686018427387904\" d=\"4611686018427387904\" r=\"3\"/></SegmentTimeline></SegmentTemplate>",
        "<SegmentTemplate media=\"$Time$\"><SegmentTimeline><S d=\"1\" r=\"49999\"/><S d=\"1\"/></SegmentTimeline></SegmentTemplate>",
        "<SegmentTemplate media=\"$Time$\" timescale=\"1000000\"><SegmentTimeline><S d=\"1\" r=\"-1\"/></SegmentTimeline></SegmentTemplate>",
        "<SegmentTemplate media=\"$Time$\"><SegmentTimeline><S d=\"604801\"/></SegmentTimeline></SegmentTemplate>",
        "<SegmentList/>", "<SegmentList><SegmentURL/></SegmentList>", "<SegmentList><SegmentURL media=\"a\" mediaRange=\"5-4\"/></SegmentList>",
        "<SegmentList><SegmentURL media=\"a\" mediaRange=\"5-\"/></SegmentList>", "<SegmentList><SegmentURL media=\"a\" mediaRange=\"0-9223372036854775807\"/></SegmentList>",
        "<SegmentList xmlns:xlink=\"http://www.w3.org/1999/xlink\" xlink:href=\"more.xml\"><SegmentURL media=\"a\"/></SegmentList>",
        "", "<SegmentBase indexRange=\"0-1\"/>",
    ]) func invalidTracks(inside: String) async {
        await #expect(performing: { try await plan(document(inside)) }, throws: isInvalid)
    }

    @Test(arguments: [
        "<MPD/>", "<MPD type=\"static\"><Period/></MPD>", "<MPD type=\"other\"><Period/></MPD>", "<MPD><Period>", "<html/>",
        "<!DOCTYPE MPD [<!ENTITY x SYSTEM \"file:///etc/passwd\">]><MPD><Period><BaseURL>&x;</BaseURL></Period></MPD>",
        "<MPD mediaPresentationDuration=\"P900Y\"><Period/></MPD>", "<MPD mediaPresentationDuration=\"soon\"><Period/></MPD>",
        "<MPD><Period start=\"PT5S\"/><Period start=\"PT1S\"/></MPD>", "<MPD><Period/><Period/></MPD>",
        "<MPD xmlns:xlink=\"http://www.w3.org/1999/xlink\"><Period xlink:href=\"https://ads.example/x\"/></MPD>",
    ]) func invalidManifests(text: String) async {
        let document = ManifestDocument(url: address, data: Data(text.utf8))
        await #expect(performing: { try await DASHFormat.inspect(document, settings: Settings(), loader: Files()) }, throws: isInvalid)
    }

    @Test func limits() async throws {
        let deep = String(repeating: "<a>", count: 40) + String(repeating: "</a>", count: 40)
        #expect(throws: EngineError.manifestInvalid("its elements are nested too deeply")) { try MPD.parse(text("<MPD>\(deep)</MPD>")) }
        #expect(throws: EngineError.manifestInvalid("the manifest is too long")) { try MPD.parse(text("<MPD>\(String(repeating: " ", count: MediaLimits.manifestBytes))</MPD>")) }
        #expect(throws: EngineError.manifestInvalid("it has too many periods")) { try MPD.parse(text("<MPD>\(String(repeating: "<Period duration=\"PT1S\"/>", count: MPD.maximumPeriods + 1))</MPD>")) }
        #expect(throws: EngineError.manifestInvalid("it has too many tracks")) {
            try MPD.parse(text("<MPD><Period><AdaptationSet>\(String(repeating: "<Representation/>", count: MediaLimits.options + 1))</AdaptationSet></Period></MPD>"))
        }
        // A long address for each of many pieces: small here, gigabytes when written out.
        let long = String(repeating: "a", count: 15_000)
        await #expect(throws: EngineError.manifestInvalid("its addresses are too long")) { try await plan(document("<SegmentTemplate media=\"\(long)$Number$\" timescale=\"4000\" duration=\"1\"/>")) }
        await #expect(performing: { try await plan(document("<SegmentTemplate media=\"\(long)\(long)$Number$\" duration=\"1\"/>")) }, throws: isInvalid)
        // The most that is allowed.
        #expect(try await plan(document("<SegmentTemplate media=\"$Number$\" timescale=\"5000\" duration=\"1\"/>")).tracks[0].pieces.count == MediaLimits.pieces)
    }

    // MARK: Choices

    @Test func optionsFromAllKindsOfSets() async throws {
        let file = "<BaseURL>f</BaseURL>"
        let document = text("""
            <MPD xmlns="urn:mpeg:dash:schema:mpd:2011" mediaPresentationDuration="PT8S"><ProgramInformation><Title>A/B Film</Title></ProgramInformation><Period>
            <AdaptationSet mimeType="video/mp4" frameRate="30000/1001"><Representation id="1" height="720" width="1280" bandwidth="2000" codecs="avc1.4d">\(file)</Representation>
              <Representation id="2" height="1080" width="1920" bandwidth="4000" codecs="hvc1.1">\(file)</Representation><Representation id="3" dependencyId="2" height="2160">\(file)</Representation></AdaptationSet>
            <AdaptationSet mimeType="video/mp4"><EssentialProperty schemeIdUri="http://dashif.org/guidelines/trickmode" value="1"/><Representation id="t" height="4000">\(file)</Representation></AdaptationSet>
            <AdaptationSet contentType="image" mimeType="image/jpeg"><Representation id="i">\(file)</Representation></AdaptationSet>
            <AdaptationSet mimeType="audio/mp4" lang="en"><Role schemeIdUri="urn:mpeg:dash:role:2011" value="description"/><Representation id="d" bandwidth="900">\(file)</Representation></AdaptationSet>
            <AdaptationSet mimeType="audio/mp4" lang="en"><Role schemeIdUri="urn:mpeg:dash:role:2011" value="main"/><Representation id="a" bandwidth="64">\(file)</Representation>
              <Representation id="b" bandwidth="128"><AudioChannelConfiguration schemeIdUri="urn:mpeg:dash:23003:3:audio_channel_configuration:2011" value="6"/>\(file)</Representation></AdaptationSet>
            <AdaptationSet mimeType="audio/mp4" lang="sw"><AudioChannelConfiguration schemeIdUri="tag:dolby.com,2014:dash:audio_channel_configuration:2011" value="FA01"/>
              <Representation id="s" bandwidth="500">\(file)</Representation></AdaptationSet>
            <AdaptationSet mimeType="application/mp4" codecs="stpp.ttml.im1t" lang="en"><Representation id="x">\(file)</Representation></AdaptationSet>
            <AdaptationSet mimeType="text/vtt" lang="en"><Representation id="v">\(file)</Representation></AdaptationSet>
            </Period></MPD>
            """)
        let manifest = try await DASHFormat.inspect(document, settings: Settings(), loader: Files())
        #expect(manifest.title == "A-B Film")
        #expect(manifest.videoOptions.map(\.id) == ["720p-2000", "1080p-4000"])
        #expect(abs((manifest.videoOptions[0].frameRate ?? 0) - 29.97) < 0.01)
        #expect(manifest.audioOptions.map(\.id) == ["en-description-900", "en-64", "en-128", "sw-500"])
        #expect(manifest.audioOptions.map(\.channels) == [nil, nil, 6, 8])
        #expect(manifest.audioOptions.map(\.isDefault) == [false, false, true, true])
        #expect(manifest.subtitleOptions.map(\.id) == ["en"])
        func sound(_ locale: String) -> [String] { MediaDefaults.selection(for: manifest, settings: Settings(), locale: Locale(identifier: locale)).audioIDs }
        #expect(sound("en_GB") == ["en-128"] && sound("sw_KE") == ["sw-500"] && sound("ja_JP") == ["en-128"])
        let selection = MediaSelection(videoID: "1080p-4000", audioIDs: ["en-128"], subtitleIDs: ["en"])
        #expect(manifest.estimatedBytes(for: selection) == 4128)
        let plan = try await plan(document, selection)
        #expect(plan.tracks.map(\.folder) == ["video", "audio-en-128", "subs-en"])
        #expect(plan.tracks.map(\.carriesAudio) == [false, false, false])
        for bad in [MediaSelection(videoID: "x"), MediaSelection(audioIDs: ["x"]), MediaSelection(videoID: "720p-2000", subtitleIDs: ["x"])] {
            await #expect(throws: EngineError.manifestChanged) { try await DASHFormat.plan(document, selection: bad, loader: Files()) }
        }
    }

    @Test func soundInsideThePicture() async throws {
        let plan = try await plan(document("<BaseURL>all.mp4</BaseURL>"))
        #expect(plan.tracks.map(\.carriesAudio) == [true])
    }

    @Test func onlyAProtectedChoiceIsRefused() async throws {
        let document = text("""
            <MPD mediaPresentationDuration="PT8S"><Period><AdaptationSet mimeType="video/mp4">
            <Representation height="360" bandwidth="1"><BaseURL>a</BaseURL></Representation>
            <Representation height="720" bandwidth="2"><ContentProtection schemeIdUri="urn:uuid:edef8ba9-79d6-4ace-a3c8-27dcd51d21ed"/><BaseURL>b</BaseURL></Representation>
            </AdaptationSet></Period></MPD>
            """)
        await #expect(throws: EngineError.drmProtected(system: "Widevine")) { try await DASHFormat.inspect(document, settings: Settings(), loader: Files()) }
        var settings = Settings()
        settings.preferredVideoHeight = 480
        _ = try await DASHFormat.inspect(document, settings: settings, loader: Files())
        #expect(try await names(DASHFormat.plan(document, selection: MediaSelection(videoID: "360p-1"), loader: Files())) == ["a"])
        await #expect(throws: EngineError.drmProtected(system: "Widevine")) { try await DASHFormat.plan(document, selection: MediaSelection(videoID: "720p-2"), loader: Files()) }
    }

    @Test func periodsAreMatchedByWhatTheyHold() async throws {
        func period(_ tracks: String, _ attributes: String = "duration=\"PT2S\"") -> String { "<Period \(attributes)><AdaptationSet mimeType=\"video/mp4\">\(tracks)</AdaptationSet></Period>" }
        func track(_ id: String, _ height: Int, _ bandwidth: Int, codec: String = "avc1.4d", file: String) -> String {
            "<Representation id=\"\(id)\" height=\"\(height)\" bandwidth=\"\(bandwidth)\" codecs=\"\(codec)\"><BaseURL>\(file)</BaseURL></Representation>"
        }
        let first = period(track("1", 720, 1000, file: "a"))
        func result(_ others: String...) async throws -> ([String], Double, Int) {
            let plan = try await plan(text("<MPD>\(first)\(others.joined())</MPD>"))
            return (names(plan), plan.duration, plan.warnings.count)
        }
        // Another id, and the closest bitrate.
        #expect(try await result(period(track("7", 720, 5000, file: "x") + track("8", 720, 1100, file: "b"))) == (["a", "b"], 4, 0))
        // The same id counts before the bitrate, but not before the size.
        #expect(try await result(period(track("1", 720, 5000, file: "b") + track("8", 720, 1000, file: "x"))) == (["a", "b"], 4, 0))
        #expect(try await result(period(track("1", 360, 1000, file: "x") + track("2", 720, 1000, file: "b"))) == (["a", "b"], 4, 0))
        #expect(try await result(period(track("1", 360, 1000, file: "x"))) == (["a"], 2, 1))
        #expect(try await result(period(track("1", 720, 1000, codec: "hvc1.1", file: "x"))) == (["a"], 2, 1))
        // One that does not fit ends it, even if a later one would.
        #expect(try await result(period(track("1", 720, 1, file: "b")), period(track("1", 360, 1, file: "x"))) == (["a"], 2, 1))
        // Empty ones do not count.
        #expect(try await result(period("", "duration=\"PT0S\""), period(track("1", 720, 1, file: "b"))) == (["a", "b"], 4, 0))
    }

    @Test func subtitlesMayBeMissingInAPeriod() async throws {
        let picture = "<AdaptationSet mimeType=\"video/mp4\"><Representation id=\"v\"><BaseURL>v</BaseURL></Representation></AdaptationSet>"
        func subtitle(_ language: String) -> String { "<AdaptationSet mimeType=\"text/vtt\" lang=\"\(language)\"><Representation id=\"s\"><BaseURL>s</BaseURL></Representation></AdaptationSet>" }
        let document = text("<MPD><Period duration=\"PT2S\">\(picture)\(subtitle("en"))</Period><Period duration=\"PT3S\">\(picture)</Period><Period duration=\"PT4S\">\(picture)\(subtitle("eng"))</Period></MPD>")
        let plan = try await plan(document, MediaSelection(videoID: "video", subtitleIDs: ["en"]))
        #expect(plan.tracks[1].parts == [MediaPart(pieces: 1, start: 0), MediaPart(pieces: 0, start: 2), MediaPart(pieces: 1, start: 5)])
        #expect(plan.tracks[0].parts.map(\.pieces) == [1, 1, 1])
    }

    // MARK: Fuzz

    @Test func V16_mutatedManifests() async throws {
        let samples = [
            """
            <?xml version="1.0"?>
            <MPD xmlns="urn:mpeg:dash:schema:mpd:2011" type="static" mediaPresentationDuration="PT0H0M12.5S"><BaseURL>https://cdn.example/a/</BaseURL>
            <Period id="0" start="PT0S" duration="PT6S"><AdaptationSet contentType="video" mimeType="video/mp4" frameRate="25/1">
            <SegmentTemplate timescale="90000" initialization="$RepresentationID$/i.mp4" media="$RepresentationID$/$Time%05d$.m4s" presentationTimeOffset="900">
            <SegmentTimeline><S t="900" d="180000" r="1"/><S d="90000" r="-1"/></SegmentTimeline></SegmentTemplate>
            <Representation id="v" width="640" height="360" bandwidth="500000" codecs="avc1.4d401f"/></AdaptationSet>
            <AdaptationSet mimeType="audio/mp4" lang="en"><Representation id="a" bandwidth="64000"><SegmentTemplate duration="2" startNumber="1" endNumber="3" media="a$Number$.m4s"/></Representation></AdaptationSet></Period>
            <Period id="1"><AdaptationSet mimeType="video/mp4"><Representation id="v" width="640" height="360"><SegmentTemplate duration="2" media="$Number$"/></Representation></AdaptationSet>
            <AdaptationSet mimeType="audio/mp4" lang="en"><Representation id="a"><BaseURL>x.m4a</BaseURL></Representation></AdaptationSet></Period></MPD>
            """,
            """
            <MPD type="static" mediaPresentationDuration="PT6S"><Period><AdaptationSet mimeType="video/webm"><Role value="main"/><Label>x</Label>
            <Representation id="1" bandwidth="9" width="2" height="2"><BaseURL>v.webm</BaseURL><SegmentList timescale="1" duration="3"><Initialization range="0-99"/>
            <SegmentURL mediaRange="100-199"/><SegmentURL mediaRange="200-299" media="b"/></SegmentList></Representation></AdaptationSet>
            <AdaptationSet mimeType="audio/mp4"><Representation id="2"><BaseURL>a.mp4</BaseURL><SegmentBase indexRange="700-900"><Initialization range="0-699"/></SegmentBase></Representation></AdaptationSet>
            <AdaptationSet mimeType="text/vtt" lang="fr"><Representation id="3"><BaseURL>s.vtt</BaseURL></Representation></AdaptationSet></Period></MPD>
            """,
        ].map { Array($0.utf8) }
        let scraps = ["\"", "<", ">", "/>", "=", "&", "&#x0;", "$", "%0", "-", "9223372036854775807", "99999999999999999999", "0", "<Period>", "</Period>", "<S d=\"1\" r=\"9999\"/>", "<!ENTITY",
                      "<![CDATA[", "file://", "PT", "\0", "é", "..", "nan", "<ContentProtection/>", "xlink:href=\"x\" "].map { Array($0.utf8) }
        var random = Generator(state: 20_261_227)
        var read = 0
        for round in 0..<5000 {
            var bytes = samples[round % 2]
            for _ in 0..<Int.random(in: 1...5, using: &random) {
                guard !bytes.isEmpty else { break }
                let place = Int.random(in: 0..<bytes.count, using: &random)
                switch Int.random(in: 0..<6, using: &random) {
                case 0: bytes[place] = UInt8.random(in: 0...255, using: &random)
                case 1: bytes.remove(at: place)
                case 2: bytes.insert(contentsOf: scraps.randomElement(using: &random) ?? [], at: place)
                case 3: bytes.removeSubrange(place..<min(bytes.count, place + Int.random(in: 1...40, using: &random)))
                case 4:
                    // Another digit, which leaves the document well-formed.
                    if let digit = bytes[place...].firstIndex(where: { (48...57).contains($0) }) { bytes.insert(UInt8.random(in: 48...57, using: &random), at: digit) }
                default: bytes.insert(contentsOf: bytes[place..<min(bytes.count, place + Int.random(in: 1...80, using: &random))], at: place)
                }
            }
            let document = ManifestDocument(url: address, data: Data(bytes))
            let loader = Files(facts: FileFacts(size: Int64(round) << 20))
            func parse() async -> (MediaManifest, MediaPlan?)? {
                _ = DASHFormat.recognises(document)
                guard let manifest = try? await DASHFormat.inspect(document, settings: Settings(), loader: loader) else { return nil }
                var selection = MediaDefaults.selection(for: manifest, settings: Settings())
                selection.subtitleIDs = manifest.subtitleOptions.map(\.id)
                return (manifest, try? await DASHFormat.plan(document, selection: selection, loader: loader))
            }
            // Processor time, since other tests and programs run beside this one. Nothing here waits.
            let start = clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID)
            let result = await parse()
            #expect(clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID) &- start < 1_000_000_000, "round \(round)")

            guard let (manifest, plan) = result else { continue }
            read += 1
            #expect((manifest.videoOptions.map(\.id) + manifest.audioOptions.map(\.id) + manifest.subtitleOptions.map(\.id)).allSatisfy(MediaID.isValid))
            guard let plan else { continue }
            for piece in plan.tracks.flatMap(\.pieces) where !piece.url.isWebURL || !WorkingDirectory.isSafeName(piece.file) { Issue.record("\(piece)") }
            for track in plan.tracks where !track.parts.isEmpty { #expect(track.parts.reduce(0) { $0 + $1.pieces } == track.pieces.count) }
        }
        // Enough of them get past the XML reader.
        #expect(read > 500)
    }
}
