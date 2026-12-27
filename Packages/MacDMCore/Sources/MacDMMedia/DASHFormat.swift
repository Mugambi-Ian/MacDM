import Foundation
import MacDMModels

/// MPEG-DASH, static presentations (spec/08 section 4).
enum DASHFormat: ManifestFormat {
    static func recognises(_ document: ManifestDocument) -> Bool { MPD.isManifest(document.data) }

    static func inspect(_ document: ManifestDocument, settings: Settings, loader: any ManifestLoading) async throws -> MediaManifest {
        let mpd = try MPD.parse(document)
        let catalogue = try DASHCatalogue(mpd)
        var manifest = MediaManifest(kind: .dash, title: mpd.title.map(FileName.sanitise) ?? HLSFormat.title(document.url))
        manifest.videoOptions = catalogue.videos.map(\.option)
        manifest.audioOptions = catalogue.audios.map(\.option)
        manifest.subtitleOptions = catalogue.subtitles.map(\.option)
        // Whatever would be refused later is refused now.
        let choice = try catalogue.resolve(MediaDefaults.selection(for: manifest, settings: settings))
        let duration = try choice.durations().reduce(0, +)
        if duration > 0 { manifest.duration = .seconds(duration) }
        return manifest
    }

    static func plan(_ document: ManifestDocument, selection: MediaSelection, loader: any ManifestLoading) async throws -> MediaPlan {
        let mpd = try MPD.parse(document)
        let choice = try DASHCatalogue(mpd).resolve(selection)
        let durations = try choice.durations()
        var plan = MediaPlan(tracks: [], duration: durations.reduce(0, +))
        for track in choice.tracks {
            plan.tracks.append(try await self.plan(track, durations: durations, isMultipart: choice.periods.count > 1, loader: loader))
        }
        guard plan.tracks.reduce(0, { $0 + $1.pieces.count }) <= MediaLimits.pieces * 2 else { throw EngineError.manifestInvalid("it has too many pieces") }

        if choice.isCut {
            plan.warnings.append("This stream has \(mpd.periods.count) parts that do not fit together, so only the first one is saved.")
        }
        let others = mpd.periods.prefix(choice.periods.count).flatMap(\.otherSubtitles)
        if !others.isEmpty {
            let names = others.reduce(into: [String]()) { if !$0.contains($1) { $0.append($1) } }.prefix(10).map { "“\($0)”" }
            plan.warnings.append("Subtitles that are not WebVTT were left out: \(names.joined(separator: ", ")).")
        }
        // Only Matroska holds every codec that comes in WebM.
        if choice.tracks.contains(where: { $0.parts.contains { $0?.isWebM == true } }) { plan.container = .mkv }
        return plan
    }

    private static func plan(_ track: DASHChoice.Track, durations: [Double], isMultipart: Bool, loader: any ManifestLoading) async throws -> TrackPlan {
        var pieces: [PiecePlan] = []
        var parts: [MediaPart] = []
        var fingerprint = Fingerprint()
        var initializations = 0
        var start = 0.0
        func addInitialization(_ segment: DASHSegment?) {
            guard let segment else { return }
            pieces.append(PiecePlan(url: segment.url, range: segment.range, file: initializations == 0 ? "init.mp4" : "init-\(initializations).mp4", duration: 0))
            initializations += 1
        }
        for (index, representation) in track.parts.enumerated() {
            defer { start += durations[index] }
            let before = pieces.count
            guard let representation else {
                // Subtitles that this period does not have.
                parts.append(MediaPart(pieces: 0, start: start))
                continue
            }
            let segments = track.segments[index] ?? DASHSegments(media: [])
            fingerprint.add(representation.id)
            fingerprint.add(Int64(representation.bandwidth ?? 0))
            fingerprint.add(Int64(segments.fingerprint.value))
            addInitialization(segments.initialization)
            func add(_ segment: DASHSegment) {
                pieces.append(PiecePlan(url: segment.url, range: segment.range, file: HLSFormat.pieceName(pieces.count - initializations, representation.fileExtension),
                                        duration: segment.duration, isOptional: segment.isOptional))
            }
            if segments.isWholeFile, representation.kind != .subtitle {
                let file = segments.media[0]
                if let facts = try await loader.facts(about: file.url) {
                    // Another version of the file must not be mixed with what is there already.
                    fingerprint.add(facts.size)
                    fingerprint.add(facts.validator ?? "")
                    let ranges = try chunks(facts.size)
                    for range in ranges { add(DASHSegment(url: file.url, range: range, duration: durations[index] / Double(ranges.count))) }
                } else {
                    // The server does not serve parts of files.
                    add(DASHSegment(url: file.url, duration: durations[index]))
                }
            } else {
                segments.media.forEach(add)
            }
            parts.append(MediaPart(pieces: pieces.count - before, start: start))
        }
        let first = track.parts.lazy.compactMap(\.self).first
        return TrackPlan(id: track.id, kind: track.kind, mediaSequence: fingerprint.value, pieces: pieces,
                         assembly: track.kind == .subtitle ? .webVTT : .concatenation(fileExtension: first?.fileExtension ?? "mp4"),
                         bitrate: first?.bandwidth, codecs: first?.codecs ?? [], language: first?.language, carriesAudio: track.carriesAudio,
                         parts: isMultipart ? parts : [])
    }

    static let chunkBytes: Int64 = 4 << 20
    static let maximumChunks: Int64 = 5000

    /// A single file is fetched in ranges, like any other download, so that a pause loses little.
    static func chunks(_ size: Int64) throws(EngineError) -> [Range<Int64>] {
        guard size > 0, size <= 1 << 44 else { throw .manifestInvalid("a file of \(size) bytes") }
        let length = max(chunkBytes, (size + maximumChunks - 1) / maximumChunks)
        return stride(from: 0, to: size, by: Int64.Stride(length)).map { $0..<min(size, $0 + length) }
    }
}

/// What can be chosen: the tracks of the first period.
struct DASHCatalogue {
    struct Entry<Option: Sendable>: Sendable {
        var option: Option
        var track: DASHTrack
    }

    private(set) var videos: [Entry<VideoOption>] = []
    private(set) var audios: [Entry<AudioOption>] = []
    private(set) var subtitles: [Entry<SubtitleOption>] = []
    private let periods: [DASHPeriod]

    init(_ mpd: MPD) throws(EngineError) {
        periods = mpd.periods
        var videoIDs = Set<String>(), audioIDs = Set<String>(), subtitleIDs = Set<String>()
        for track in mpd.periods.first?.tracks ?? [] {
            switch track.kind {
            case .video:
                let id = MediaID.make(track.height.map { "\($0)p" } ?? "video", track.bandwidth.map(String.init), taken: &videoIDs)
                videos.append(Entry(option: VideoOption(id: id, width: track.width, height: track.height, bitrate: track.bandwidth, codecs: track.codecs,
                                                        frameRate: track.frameRate), track: track))
            case .audio:
                let name = track.label ?? track.roles.first { $0 != "main" }
                let id = MediaID.make(track.language ?? "audio", name, track.bandwidth.map(String.init), taken: &audioIDs)
                audios.append(Entry(option: AudioOption(id: id, language: track.language, name: name, channels: track.channels, bitrate: track.bandwidth,
                                                        codecs: track.codecs), track: track))
            case .subtitle:
                let id = MediaID.make(track.language ?? "subtitles", track.label, taken: &subtitleIDs)
                subtitles.append(Entry(option: SubtitleOption(id: id, language: track.language, name: track.label), track: track))
            }
        }
        guard !videos.isEmpty || !audios.isEmpty else { throw .manifestInvalid("it has no video or sound") }
        markDefaults()
    }

    /// One for each language: the best of its first adaptation set (section 4.2), passing over
    /// commentary and descriptions when there is anything else.
    private mutating func markDefaults() {
        var languages = Set<String?>()
        for language in audios.map(\.option.language) where languages.insert(language).inserted {
            let candidates = audios.filter { $0.option.language == language }
            let usual = candidates.first { $0.track.isUsualSound } ?? candidates.first
            var best: Int?
            for index in audios.indices where audios[index].track.set == usual?.track.set && audios[index].option.language == language {
                if best.map({ audios[$0].option.bitrate ?? 0 < audios[index].option.bitrate ?? 0 }) ?? true { best = index }
            }
            if let best { audios[best].option.isDefault = true }
        }
    }

    /// The chosen tracks through all periods. Refuses copy protection.
    func resolve(_ selection: MediaSelection) throws(EngineError) -> DASHChoice {
        var chosen: [(id: String, track: DASHTrack)] = []
        if let id = selection.videoID {
            guard let entry = videos.first(where: { $0.option.id == id }) else { throw .manifestChanged }
            chosen.append((id, entry.track))
        }
        for id in selection.audioIDs where !chosen.contains(where: { $0.id == id && $0.track.kind == .audio }) {
            guard let entry = audios.first(where: { $0.option.id == id }) else { throw .manifestChanged }
            chosen.append((id, entry.track))
        }
        guard !chosen.isEmpty else { throw .manifestInvalid("nothing was selected") }
        var texts: [(id: String, track: DASHTrack)] = []
        for id in selection.subtitleIDs where !texts.contains(where: { $0.id == id }) {
            guard let entry = subtitles.first(where: { $0.option.id == id }) else { throw .manifestChanged }
            texts.append((id, entry.track))
        }

        var parts = chosen.map { [$0.track] }
        var count = 1
        for period in periods.dropFirst() {
            let matches = chosen.compactMap { period.equivalent(of: $0.track) }
            guard matches.count == chosen.count else { break }
            for (index, match) in matches.enumerated() { parts[index].append(match) }
            count += 1
        }
        let isCut = count < periods.count
        if isCut {
            // All of it or the first period: what follows a gap would be out of place.
            count = 1
            parts = parts.map { Array($0.prefix(1)) }
        }
        let used = Array(periods.prefix(count))
        for track in parts.joined() {
            if let system = track.protection { throw .drmProtected(system: system) }
        }

        var choice = DASHChoice(periods: used, tracks: [], isCut: isCut)
        for (index, (id, track)) in chosen.enumerated() {
            // Sound that comes with the picture is used when none was chosen beside it.
            let carriesAudio = track.kind == .video && (audios.isEmpty || (track.hasSoundCodec && selection.audioIDs.isEmpty))
            try choice.add(id: id, kind: track.kind, parts: parts[index], carriesAudio: carriesAudio)
        }
        for (id, track) in texts {
            let parts = [track] + used.dropFirst().map { $0.equivalent(of: track) }
            for case let part? in parts { if let system = part.protection { throw .drmProtected(system: system) } }
            try choice.add(id: id, kind: .subtitle, parts: parts, carriesAudio: false)
        }
        return choice
    }
}

struct DASHChoice: Sendable {
    struct Track: Sendable {
        var id: String
        var kind: MediaTrackKind
        /// One for each period; nil for subtitles that a period lacks.
        var parts: [DASHTrack?]
        var segments: [DASHSegments?]
        var carriesAudio: Bool
    }

    var periods: [DASHPeriod]
    var tracks: [Track]
    /// Later periods were left out.
    var isCut: Bool

    fileprivate mutating func add(id: String, kind: MediaTrackKind, parts: [DASHTrack?], carriesAudio: Bool) throws(EngineError) {
        var segments: [DASHSegments?] = []
        for (index, part) in parts.enumerated() {
            segments.append(try part?.segments(in: periods[index], isLast: index == periods.count - 1))
        }
        tracks.append(Track(id: id, kind: kind, parts: parts, segments: segments, carriesAudio: carriesAudio))
    }

    /// Seconds, by period.
    func durations() throws(EngineError) -> [Double] {
        let result = periods.indices.map { index in
            periods[index].duration ?? tracks.compactMap { $0.segments[index]?.duration }.max() ?? 0
        }
        guard result.reduce(0, +) <= MediaLimits.duration else { throw .manifestInvalid("it is too long") }
        return result
    }
}

extension DASHPeriod {
    /// The track that continues `other` here: the same kind, codec, and size or language. Of
    /// several, the one with the same id, else the one closest in bitrate.
    func equivalent(of other: DASHTrack) -> DASHTrack? {
        let candidates = tracks.filter { $0.canContinue(other) }
        if let same = candidates.first(where: { $0.id == other.id && !other.id.isEmpty }) { return same }
        let labelled = candidates.filter { $0.label == other.label && $0.roles == other.roles }
        func distance(_ track: DASHTrack) -> Int { abs((track.bandwidth ?? 0) - (other.bandwidth ?? 0)) }
        return (labelled.isEmpty ? candidates : labelled).min { distance($0) < distance($1) }
    }
}

extension DASHTrack {
    /// What people expect to hear.
    var isUsualSound: Bool { !isAlternative && roles.allSatisfy { ["main", "dub", "caption", "subtitle"].contains($0) } }

    /// Both can be put one after the other without encoding anything again. What a manifest does not
    /// say does not count against it.
    func canContinue(_ other: DASHTrack) -> Bool {
        func agrees<Value: Equatable>(_ a: Value?, _ b: Value?) -> Bool { a == nil || b == nil || a == b }
        guard content == other.content else { return false }
        guard codecs.isEmpty || other.codecs.isEmpty || Self.families(codecs) == Self.families(other.codecs) else { return false }
        switch kind {
        case .video: return agrees(width, other.width) && agrees(height, other.height)
        case .audio: return Self.code(language) == Self.code(other.language) && agrees(samplingRate, other.samplingRate) && agrees(channels, other.channels)
        case .subtitle: return Self.code(language) == Self.code(other.language)
        }
    }

    private static func families(_ codecs: [String]) -> Set<Substring> {
        Set(codecs.compactMap { $0.split(separator: ".").first })
    }

    /// `en` and `eng` are the same.
    private static func code(_ language: String?) -> String? {
        language.map { Locale.Language(identifier: $0).languageCode?.identifier(.alpha3) ?? $0.lowercased() }
    }
}
