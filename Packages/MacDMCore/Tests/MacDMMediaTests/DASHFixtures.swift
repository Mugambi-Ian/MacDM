import Foundation
@testable import MacDMMedia
import Testing

/// DASH streams, made by ffmpeg's own muxer or written by hand around fragmented files it made.
extension Fixture {
    enum Shape: String, CaseIterable {
        /// `SegmentTemplate` with `$Number$` and one duration for all.
        case number
        /// `SegmentTemplate` with `$Time$` and a `SegmentTimeline`.
        case timeline
        /// `SegmentList` with byte ranges of one file per track.
        case list

        var options: [String] {
            switch self {
            case .number: ["-use_template", "1", "-use_timeline", "0"]
            case .timeline: ["-use_template", "1", "-use_timeline", "1"]
            case .list: ["-single_file", "1", "-single_file_name", "$NAME$-$RepresentationID$.mp4"]
            }
        }
    }

    /// `<name>.mpd` with one picture track per height and one sound track per language. The pieces are
    /// called `<name>-<track>-<number or time>.m4s`, and the initialisation segments `<name>-<track>-init.m4s`.
    func dash(_ name: String, _ shape: Shape, heights: [Int] = [180], languages: [String] = ["en"], seconds: Double = Fixture.seconds,
              type: String = "mp4", codecs: [String] = [], extra: [String] = []) async throws {
        var arguments = Self.source(seconds)
        for index in languages.indices { arguments += Self.tone(440 + 220 * index, seconds) }
        for _ in heights { arguments += ["-map", "0:v"] }
        for index in languages.indices { arguments += ["-map", "\(index + 1):a", "-metadata:s:a:\(index)", "language=\(languages[index])"] }
        arguments += codecs.isEmpty ? ["-c:v", "libx264", "-preset", "ultrafast", "-pix_fmt", "yuv420p", "-c:a", "aac"] : codecs
        arguments += ["-g", "25", "-keyint_min", "25"]
        for (index, height) in heights.enumerated() { arguments += ["-filter:v:\(index)", "scale=-2:\(height)", "-b:v:\(index)", "\(height * 2)k"] }
        let sets = ["id=0,streams=" + heights.indices.map(String.init).joined(separator: ",")]
            + languages.indices.map { "id=\($0 + 1),streams=\(heights.count + $0)" }
        let piece = shape == .timeline ? "$Time$" : "$Number%05d$"
        try await ffmpeg(arguments + extra + ["-f", "dash", "-seg_duration", "1", "-dash_segment_type", type, "-adaptation_sets", sets.joined(separator: " "),
                                              "-init_seg_name", "\(name)-$RepresentationID$-init.m4s", "-media_seg_name", "\(name)-$RepresentationID$-\(piece).m4s"]
            + shape.options.map { $0.replacingOccurrences(of: "$NAME$", with: name) } + ["\(name).mpd"])
        // The sound begins 1024 samples before 0. ffmpeg calls the first piece that, but writes 0.
        for file in try pieces(name) where file.contains("--") {
            let fixed = file.replacing(/--\d+/, with: "-0")
            try FileManager.default.moveItem(at: server.folder.appending(path: file), to: server.folder.appending(path: fixed))
        }
    }

    /// The pieces on the disk, which are what ffmpeg made, without the initialisation segments.
    func pieces(_ prefix: String) throws -> Set<String> {
        Set(try FileManager.default.contentsOfDirectory(atPath: server.folder.path(percentEncoded: false)).filter {
            $0.hasPrefix(prefix) && $0.hasSuffix(".m4s") && !$0.hasSuffix("-init.m4s")
        })
    }

    /// One fragmented file with an index of all its fragments. Returns the range of the index.
    func indexed(_ name: String, video: Bool, extra: [String] = []) async throws -> String {
        let input = video ? Self.source() + ["-c:v", "libx264", "-preset", "ultrafast", "-g", "25", "-pix_fmt", "yuv420p"] : Self.tone(440) + Self.sound
        try await ffmpeg(input + extra + ["-movflags", "+frag_keyframe+empty_moov+default_base_moof+global_sidx"] + (video ? [] : ["-frag_duration", "1000000"]) + ["-f", "mp4", name])
        let data = try Data(contentsOf: server.folder.appending(path: name))
        let mark = try #require(data.firstRange(of: Data("sidx".utf8)))
        let start = mark.lowerBound - 4
        let size = data[start..<mark.lowerBound].reduce(0) { $0 << 8 | Int($1) }
        return "\(start)-\(start + size - 1)"
    }

    static func mpd(_ periods: String, type: String = "static", duration: Double? = seconds) -> String {
        """
        <?xml version="1.0" encoding="utf-8"?>
        <MPD xmlns="urn:mpeg:dash:schema:mpd:2011" type="\(type)"\(duration.map { " mediaPresentationDuration=\"PT\($0)S\"" } ?? "")>
        \(periods)
        </MPD>
        """
    }

    /// Picture and sound of a stream made by `dash(_:.number)`.
    static func numbered(_ name: String, height: Int = 180, id: String = "", protection: String = "", query: String = "") -> String {
        func template(_ track: Int) -> String {
            "<SegmentTemplate duration=\"1\" initialization=\"\(name)-\(track)-init.m4s\(query)\" media=\"\(name)-\(track)-$Number%05d$.m4s\(query)\"/>"
        }
        return """
            <AdaptationSet contentType="video" mimeType="video/mp4">\(protection)
              <Representation id="v\(id)" codecs="avc1.42c00c" width="\(height * 16 / 9)" height="\(height)" bandwidth="300000">\(template(0))</Representation>
            </AdaptationSet>
            <AdaptationSet contentType="audio" mimeType="audio/mp4" lang="en">
              <Representation id="a\(id)" codecs="mp4a.40.2" audioSamplingRate="48000" bandwidth="69000">\(template(1))</Representation>
            </AdaptationSet>
            """
    }
}
