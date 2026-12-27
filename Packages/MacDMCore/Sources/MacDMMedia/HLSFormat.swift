import Foundation
import MacDMModels

/// HTTP Live Streaming (spec/08 section 3).
enum HLSFormat: ManifestFormat {
    static func recognises(_ document: ManifestDocument) -> Bool { HLSPlaylist.isPlaylist(document.data) }

    // MARK: Choices

    static func inspect(_ document: ManifestDocument, settings: Settings, loader: any ManifestLoading) async throws -> MediaManifest {
        var manifest = MediaManifest(kind: .hls, title: title(document.url))
        switch try HLSPlaylist.parse(document) {
        case .media(let media):
            try check(media)
            manifest.videoOptions = [VideoOption(id: HLSCatalogue.onlyVideo)]
            manifest.duration = .seconds(media.duration)
            manifest.protection = media.isEncrypted ? .aes128 : .none
        case .master(let master):
            let catalogue = HLSCatalogue(master)
            manifest.videoOptions = catalogue.videos.map(\.option)
            manifest.audioOptions = catalogue.audios.map(\.option)
            manifest.subtitleOptions = catalogue.subtitles.map(\.option)
            // Whether the stream is live or protected is written in the media playlists only.
            for url in try catalogue.playlists(for: MediaDefaults.selection(for: manifest, settings: settings)) {
                let media = try await load(url, loader)
                manifest.duration = max(manifest.duration ?? .zero, .seconds(media.duration))
                if media.isEncrypted { manifest.protection = .aes128 }
            }
        }
        return manifest
    }

    private static func title(_ url: URL) -> String? {
        // Playlists are usually called "master" or "index"; the folder says more.
        let folder = url.deletingLastPathComponent().lastPathComponent
        let name = folder.isEmpty || folder == "/" ? url.deletingPathExtension().lastPathComponent : folder
        return name.isEmpty || name == "/" ? nil : FileName.sanitise(name)
    }

    private static func load(_ url: URL, _ loader: any ManifestLoading) async throws -> HLSMedia {
        let document = try await loader.load(url)
        guard case .media(let media) = try HLSPlaylist.parse(document) else {
            // One level only: a list of variants leads to lists of segments.
            throw EngineError.manifestInvalid("a variant that lists variants")
        }
        try check(media)
        return media
    }

    private static func check(_ media: HLSMedia) throws(EngineError) {
        guard media.isEnded else { throw .liveStreamUnsupported }
        guard !media.segments.isEmpty else { throw .manifestInvalid("it has no pieces") }
    }

    // MARK: Plan

    static func plan(_ document: ManifestDocument, selection: MediaSelection, loader: any ManifestLoading) async throws -> MediaPlan {
        var builder = Builder()
        switch try HLSPlaylist.parse(document) {
        case .media(let media):
            try check(media)
            guard selection.videoID ?? HLSCatalogue.onlyVideo == HLSCatalogue.onlyVideo else { throw EngineError.manifestChanged }
            builder.add(media, id: HLSCatalogue.onlyVideo, kind: .video, carriesAudio: true)
        case .master(let master):
            let catalogue = HLSCatalogue(master)
            let video = try catalogue.video(selection.videoID)
            let audios = try selection.audioIDs.map { try catalogue.audio($0, for: video) }
            if let video {
                // Without alternatives, whatever sound there is comes with the picture.
                let carriesAudio = catalogue.audios.isEmpty || audios.contains { $0.url == nil }
                builder.add(try await load(video.variant.url, loader), id: video.option.id, kind: .video, bitrate: video.option.bitrate,
                            codecs: video.variant.codecs, carriesAudio: carriesAudio)
            }
            for audio in audios {
                guard let url = audio.url else { continue }
                builder.add(try await load(url, loader), id: audio.id, kind: .audio, bitrate: audio.bitrate, codecs: audio.codecs, language: audio.language)
            }
            for id in selection.subtitleIDs {
                guard let subtitle = catalogue.subtitles.first(where: { $0.option.id == id }) else { throw EngineError.manifestChanged }
                builder.addSubtitle(try await load(subtitle.url, loader), option: subtitle.option)
            }
        }
        guard builder.plan.tracks.contains(where: { $0.kind != .subtitle }) else { throw EngineError.manifestInvalid("nothing was selected") }
        guard builder.plan.tracks.reduce(0, { $0 + $1.pieces.count }) <= MediaLimits.pieces * 2 else { throw EngineError.manifestInvalid("it has too many pieces") }
        return builder.plan
    }

    /// Turns media playlists into tracks and local playlists.
    struct Builder {
        var plan = MediaPlan(tracks: [], duration: 0)
        private var keyFiles: [URL: String] = [:]

        mutating func add(_ media: HLSMedia, id: String, kind: MediaTrackKind, bitrate: Int? = nil, codecs: [String] = [],
                          language: String? = nil, carriesAudio: Bool = false) {
            guard !plan.tracks.contains(where: { $0.id == id && $0.kind == kind }) else { return }
            let folder = TrackPlan.folder(kind: kind, id: id)
            let (pieces, playlist) = localise(media, folder: folder)
            plan.tracks.append(TrackPlan(id: id, kind: kind, mediaSequence: media.mediaSequence, pieces: pieces, assembly: .playlist(playlist),
                                         bitrate: bitrate, codecs: codecs, language: language, carriesAudio: carriesAudio))
            plan.duration = max(plan.duration, media.duration)
            if media.gaps > 0 { plan.warnings.append("Some pieces of this stream are missing on the server.") }
        }

        mutating func addSubtitle(_ media: HLSMedia, option: SubtitleOption) {
            let label = option.name ?? option.language ?? option.id
            guard !media.segments.contains(where: { $0.map != nil }) else {
                return plan.warnings.append("The subtitles “\(label)” are not WebVTT and were left out.")
            }
            guard !media.isEncrypted else {
                return plan.warnings.append("The subtitles “\(label)” are encrypted and were left out.")
            }
            guard !plan.tracks.contains(where: { $0.id == option.id && $0.kind == .subtitle }) else { return }
            let pieces = media.segments.enumerated().map { index, segment in
                PiecePlan(url: segment.url, range: segment.range, file: HLSFormat.pieceName(index, "vtt"), duration: segment.duration)
            }
            plan.tracks.append(TrackPlan(id: option.id, kind: .subtitle, mediaSequence: media.mediaSequence, pieces: pieces, assembly: .webVTT,
                                         language: option.language))
        }

        /// The playlist ffmpeg gets. Every name in it is made here.
        private mutating func localise(_ media: HLSMedia, folder: String) -> ([PiecePlan], String) {
            var pieces: [PiecePlan] = []
            var maps: [HLSMap: String] = [:]
            var currentMap: HLSMap?
            var currentKey = "METHOD=NONE"
            let longest = media.segments.map(\.duration).max() ?? 1
            var lines = ["#EXTM3U", "#EXT-X-VERSION:7", "#EXT-X-TARGETDURATION:\(max(1, Int(longest.rounded(.up))))",
                         "#EXT-X-MEDIA-SEQUENCE:\(media.mediaSequence)", "#EXT-X-PLAYLIST-TYPE:VOD"]
            for (index, segment) in media.segments.enumerated() {
                if segment.isDiscontinuity { lines.append("#EXT-X-DISCONTINUITY") }
                // The order matters: a key applies to the initialisation segments named after it too.
                if let map = segment.map, map != currentMap {
                    let file = maps[map] ?? (maps.isEmpty ? "init.mp4" : "init-\(maps.count).mp4")
                    if maps[map] == nil {
                        maps[map] = file
                        pieces.append(PiecePlan(url: map.url, range: map.range, file: file, duration: 0))
                    }
                    let key = keyLine(map.key, sequence: segment.sequence)
                    if key != currentKey { lines.append("#EXT-X-KEY:\(key)") }
                    currentKey = key
                    lines.append("#EXT-X-MAP:URI=\"\(folder)/\(file)\"")
                    currentMap = map
                }
                let key = keyLine(segment.key, sequence: segment.sequence)
                if key != currentKey { lines.append("#EXT-X-KEY:\(key)") }
                currentKey = key
                let file = HLSFormat.pieceName(index, HLSFormat.fileExtension(segment))
                pieces.append(PiecePlan(url: segment.url, range: segment.range, file: file, duration: segment.duration))
                lines.append("#EXTINF:\(String(format: "%.6f", locale: Locale(identifier: "en_US_POSIX"), segment.duration)),")
                lines.append("\(folder)/\(file)")
            }
            lines.append("#EXT-X-ENDLIST")
            return (pieces, lines.joined(separator: "\n") + "\n")
        }

        private mutating func keyLine(_ key: HLSKey?, sequence: Int) -> String {
            guard let key else { return "METHOD=NONE" }
            // Always written out: a left-out gap would shift the sequence numbers it defaults to.
            return "METHOD=AES-128,URI=\"keys/\(keyFile(key.url))\",IV=0x\(key.iv ?? HLSFormat.hex(sequence))"
        }

        private mutating func keyFile(_ url: URL) -> String {
            if let known = keyFiles[url] { return known }
            let file = "\(keyFiles.count).key"
            keyFiles[url] = file
            plan.keys.append(KeyPlan(url: url, file: file))
            return file
        }
    }

    static func pieceName(_ index: Int, _ suffix: String) -> String {
        let digits = String(index)
        return String(repeating: "0", count: max(0, 5 - digits.count)) + digits + "." + suffix
    }

    private static func hex(_ number: Int) -> String {
        let digits = String(number, radix: 16)
        return String(repeating: "0", count: 32 - digits.count) + digits
    }

    /// ffmpeg looks at the extension as well as the content, so a known one is kept.
    private static func fileExtension(_ segment: HLSSegment) -> String {
        let found = segment.url.pathExtension.lowercased()
        if segment.map != nil { return ["m4s", "mp4", "m4a", "m4v", "cmfv", "cmfa"].contains(found) ? found : "m4s" }
        return ["ts", "aac", "mp3", "ac3", "ec3", "eac3", "mp4", "m4s", "m4a", "m4v"].contains(found) ? found : "ts"
    }
}

/// A master playlist as a list of choices.
struct HLSCatalogue {
    /// Id of the only choice when a media playlist was given directly.
    static let onlyVideo = "main"

    struct Video {
        var option: VideoOption
        var variant: HLSVariant
        /// Several when the same pieces are offered with different sound.
        var audioGroups: [String]
    }

    /// One language and name, whichever group it is in.
    struct Audio {
        var option: AudioOption
        var renditions: [HLSRendition]
        /// For a stream that has sound only.
        var variant: HLSVariant?
    }

    struct Subtitle {
        var option: SubtitleOption
        var url: URL
    }

    struct ResolvedAudio {
        var id: String
        /// nil: it is part of the video's pieces.
        var url: URL?
        var language: String?
        var bitrate: Int?
        var codecs: [String]
    }

    private(set) var videos: [Video] = []
    private(set) var audios: [Audio] = []
    private(set) var subtitles: [Subtitle] = []

    init(_ master: HLSMaster) {
        var ids = Set<String>()
        let pictures = master.variants.filter { !Self.isAudioOnly($0) }
        for variant in pictures {
            // The same address again (another sound), or the same thing elsewhere (a backup).
            if let index = videos.firstIndex(where: { $0.variant.url == variant.url || Self.isBackup($0.variant, variant) }) {
                if videos[index].variant.url == variant.url, let group = variant.audioGroup, !videos[index].audioGroups.contains(group) {
                    videos[index].audioGroups.append(group)
                }
                continue
            }
            let id = MediaID.make(variant.height.map { "\($0)p" } ?? "video", variant.bandwidth.map(String.init), taken: &ids)
            videos.append(Video(option: VideoOption(id: id, width: variant.width, height: variant.height, bitrate: variant.bandwidth,
                                                    codecs: variant.codecs, frameRate: variant.frameRate),
                                variant: variant, audioGroups: variant.audioGroup.map { [$0] } ?? []))
        }

        ids = []
        if videos.isEmpty {
            for variant in master.variants {
                let id = MediaID.make("audio", variant.bandwidth.map(String.init), taken: &ids)
                audios.append(Audio(option: AudioOption(id: id, bitrate: variant.bandwidth, codecs: variant.codecs), renditions: [], variant: variant))
            }
            // The best one is the default.
            if let best = audios.indices.max(by: { (audios[$0].option.bitrate ?? 0) < (audios[$1].option.bitrate ?? 0) }) { audios[best].option.isDefault = true }
        } else {
            let used = Set(videos.flatMap(\.audioGroups))
            for rendition in master.renditions where rendition.kind == .audio && used.contains(rendition.group) {
                if let index = audios.firstIndex(where: { Self.isSame($0.renditions[0], rendition) }) {
                    audios[index].renditions.append(rendition)
                    if rendition.isDefault { audios[index].option.isDefault = true }
                    continue
                }
                let id = MediaID.make(rendition.language, rendition.name, taken: &ids)
                audios.append(Audio(option: AudioOption(id: id, language: rendition.language, name: rendition.name.isEmpty ? nil : rendition.name,
                                                        channels: rendition.channels, isDefault: rendition.isDefault),
                                    renditions: [rendition]))
            }
        }

        ids = []
        for rendition in master.renditions where rendition.kind == .subtitles {
            guard let url = rendition.url, !subtitles.contains(where: {
                $0.option.language == rendition.language && $0.option.name ?? "" == rendition.name
            }) else { continue }
            let id = MediaID.make(rendition.language, rendition.name, taken: &ids)
            subtitles.append(Subtitle(option: SubtitleOption(id: id, language: rendition.language, name: rendition.name.isEmpty ? nil : rendition.name), url: url))
        }
    }

    private static func isSame(_ a: HLSRendition, _ b: HLSRendition) -> Bool { a.language == b.language && a.name == b.name && a.channels == b.channels }

    private static func isBackup(_ a: HLSVariant, _ b: HLSVariant) -> Bool {
        guard a.bandwidth != nil, a.height != nil else { return false }
        var copy = b
        copy.url = a.url
        return a == copy
    }

    private static func isAudioOnly(_ variant: HLSVariant) -> Bool {
        guard variant.height == nil, !variant.codecs.isEmpty else { return false }
        let sound = ["mp4a", "ac-3", "ec-3", "ac-4", "opus", "flac", "alac", "mp3"]
        return variant.codecs.allSatisfy { codec in sound.contains { codec.lowercased().hasPrefix($0) } }
    }

    // MARK: Resolving a selection

    func video(_ id: String?) throws(EngineError) -> Video? {
        guard let id else { return nil }
        guard let video = videos.first(where: { $0.option.id == id }) else { throw .manifestChanged }
        return video
    }

    /// The chosen sound in the group that belongs to the chosen video.
    func audio(_ id: String, for video: Video?) throws(EngineError) -> ResolvedAudio {
        guard let audio = audios.first(where: { $0.option.id == id }) else { throw .manifestChanged }
        if let variant = audio.variant {
            return ResolvedAudio(id: id, url: variant.url, bitrate: variant.bandwidth, codecs: variant.codecs)
        }
        let groups = video?.audioGroups ?? []
        let inGroup = audio.renditions.first { groups.contains($0.group) }
        // Another version of the same language, when each quality has a sound of its own.
        let sameLanguage = audios.flatMap(\.renditions).first { groups.contains($0.group) && $0.language == audio.option.language && $0.language != nil }
        let rendition = inGroup ?? sameLanguage ?? audio.renditions[0]
        return ResolvedAudio(id: id, url: rendition.url, language: rendition.language, codecs: [])
    }

    /// The media playlists that `selection` leads to.
    func playlists(for selection: MediaSelection) throws(EngineError) -> [URL] {
        let video = try video(selection.videoID)
        var result = video.map { [$0.variant.url] } ?? []
        for id in selection.audioIDs {
            if let url = try audio(id, for: video).url { result.append(url) }
        }
        return result
    }
}
