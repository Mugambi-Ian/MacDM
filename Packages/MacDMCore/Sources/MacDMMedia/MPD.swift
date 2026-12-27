import Foundation
import MacDMFeeds
import MacDMModels

/// A static DASH manifest (spec/08 section 4.1). Pure: no request is made here. Elements are found by
/// their local name, because manifests in the wild use several namespaces.
struct MPD: Sendable {
    static let maximumPeriods = 200

    var title: String?
    var periods: [DASHPeriod] = []

    /// Refuses live streams. Copy protection is noted on each representation and refused when one is chosen.
    static func parse(_ document: ManifestDocument) throws(EngineError) -> MPD {
        let root = try root(document.data)
        switch root.value("type") ?? "static" {
        case "static": break
        case "dynamic": throw .liveStreamUnsupported
        default: throw .manifestInvalid("an unknown type of presentation")
        }
        var result = MPD()
        result.title = root.child("ProgramInformation")?.child("Title").flatMap { label($0.text) }
        let base = try address(of: root, relativeTo: document.url)
        let protection = protection([root])
        let found = root.all("Period").filter { !$0.isRemoteNothing }
        guard !found.isEmpty else { throw .manifestInvalid("it has no periods") }
        guard found.count <= maximumPeriods else { throw .manifestInvalid("it has too many periods") }

        let times = try times(found, total: seconds(root, "mediaPresentationDuration"))
        var count = 0
        for (element, time) in zip(found, times) where time.duration != 0 {
            try refuseRemote(element)
            var period = DASHPeriod(start: time.start, duration: time.duration)
            let base = try address(of: element, relativeTo: base)
            for (index, set) in element.all("AdaptationSet").enumerated() where !set.isRemoteNothing {
                try refuseRemote(set)
                count += set.children.count
                guard count <= MediaLimits.options else { throw .manifestInvalid("it has too many tracks") }
                try period.add(set, index: index, in: element, base: base, manifest: document.url, protection: protection ?? Self.protection([element]))
            }
            result.periods.append(period)
        }
        guard !result.periods.isEmpty else { throw .manifestInvalid("it has no periods") }
        return result
    }

    private static func root(_ data: Data) throws(EngineError) -> SafeXML.Element {
        var limits = SafeXML.Limits()
        limits.maxBytes = MediaLimits.manifestBytes
        limits.maxDepth = 32
        // One more than allowed: an address that was cut off must not pass for a whole one.
        limits.maxAttributeBytes = MediaLimits.addressLength + 1
        let root: SafeXML.Element
        do throws(SafeXML.Failure) { root = try SafeXML.parse(data, limits: limits) } catch {
            switch error {
            case .tooLarge, .tooManyElements: throw .manifestInvalid("the manifest is too long")
            case .tooDeep: throw .manifestInvalid("its elements are nested too deeply")
            case .entities: throw .manifestInvalid("it declares entities")
            case .empty, .malformed: throw .manifestInvalid("it is not well-formed XML")
            }
        }
        guard root.localName == "MPD" else { throw .manifestInvalid("it is not a DASH manifest") }
        return root
    }

    /// Whether the first element is `MPD`, without reading the rest.
    static func isManifest(_ data: Data) -> Bool {
        // UTF-16 has a zero next to every character that matters here.
        let text = data.prefix(65_536).filter { $0 != 0 }
        var rest = text[...]
        while let start = rest.firstIndex(of: UInt8(ascii: "<")) {
            rest = rest[start...].dropFirst()
            func skip(past end: String) -> Bool {
                guard let range = rest.firstRange(of: Data(end.utf8)) else { return false }
                rest = rest[range.upperBound...]
                return true
            }
            if rest.starts(with: Data("!--".utf8)) { if !skip(past: "-->") { return false }; continue }
            if rest.first == UInt8(ascii: "?") { if !skip(past: "?>") { return false }; continue }
            if rest.first == UInt8(ascii: "!") { if !skip(past: ">") { return false }; continue }
            let name = rest.prefix(100).prefix { !" \t\r\n/>".utf8.contains($0) }
            return name.split(separator: UInt8(ascii: ":")).last.map { $0.elementsEqual("MPD".utf8) } ?? false
        }
        return false
    }

    /// When each period begins and how long it is, as far as the manifest says.
    private static func times(_ periods: [SafeXML.Element], total: Double?) throws(EngineError) -> [(start: Double, duration: Double?)] {
        var starts: [Double] = []
        var durations: [Double?] = []
        for (index, period) in periods.enumerated() {
            let previous = starts.last ?? 0
            var start = try seconds(period, "start")
            if start == nil { start = index == 0 ? 0 : durations[index - 1].map { previous + $0 } }
            guard let start, start >= previous else { throw .manifestInvalid("a period without a valid beginning") }
            if index > 0 { durations[index - 1] = min(durations[index - 1] ?? .infinity, start - previous) }
            starts.append(start)
            durations.append(try seconds(period, "duration"))
        }
        if let total, let last = starts.last {
            if durations[starts.count - 1] == nil {
                guard total >= last else { throw .manifestInvalid("a period after the end") }
                durations[starts.count - 1] = total - last
            }
        }
        guard zip(starts, durations).allSatisfy({ $0 + ($1 ?? 0) <= MediaLimits.duration }) else { throw .manifestInvalid("it is too long") }
        return zip(starts, durations).map { ($0, $1) }
    }

    // MARK: Values

    static func seconds(_ element: SafeXML.Element, _ name: String) throws(EngineError) -> Double? {
        guard let text = element.value(name) else { return nil }
        guard let seconds = seconds(text), seconds <= MediaLimits.duration else { throw .manifestInvalid("an invalid duration") }
        return seconds
    }

    /// `P1DT2H3M4.5S`. Years and months are taken as 365 and 30 days.
    static func seconds(_ text: String) -> Double? {
        var rest = Substring(text.trimmingCharacters(in: .whitespacesAndNewlines))
        guard rest.utf8.count <= 100, rest.popFirst() == "P" else { return nil }
        var isTime = false
        var total: Double?
        var digits = ""
        for character in rest {
            if character.isASCII, character.isNumber || character == "." {
                digits.append(character)
            } else if character == "T", !isTime, digits.isEmpty {
                isTime = true
            } else {
                let unit: Double
                switch (character, isTime) {
                case ("Y", false): unit = 365 * 86_400
                case ("M", false): unit = 30 * 86_400
                case ("W", false): unit = 7 * 86_400
                case ("D", false): unit = 86_400
                case ("H", true): unit = 3600
                case ("M", true): unit = 60
                case ("S", true): unit = 1
                default: return nil
                }
                guard let number = Double(digits), number.isFinite else { return nil }
                total = (total ?? 0) + number * unit
                digits = ""
            }
        }
        guard digits.isEmpty, let total, total.isFinite else { return nil }
        return total
    }

    /// Digits only.
    static func number(_ text: some StringProtocol) -> Int64? {
        let text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        return !text.isEmpty && text.utf8.allSatisfy { (48...57).contains($0) } ? Int64(text) : nil
    }

    /// `first-last`, both included.
    static func range(_ text: String) throws(EngineError) -> Range<Int64> {
        let parts = text.split(separator: "-", omittingEmptySubsequences: false)
        guard parts.count == 2, let first = number(parts[0]), let last = number(parts[1]), last >= first, last < .max - 1,
              last - first < MediaLimits.pieceBytes else { throw .manifestInvalid("an invalid byte range") }
        return first..<(last + 1)
    }

    static func resolve(_ text: String, relativeTo base: URL) throws(EngineError) -> URL {
        let text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if text.isEmpty { return base }
        guard text.utf8.count <= MediaLimits.addressLength, let url = URL(string: text, relativeTo: base)?.absoluteURL,
              url.absoluteString.utf8.count <= MediaLimits.addressLength * 2 else { throw .manifestInvalid("an address that cannot be read") }
        guard url.isWebURL else { throw .manifestInvalid("an address that is not http or https") }
        return url
    }

    /// `BaseURL` of one level. Several are alternatives; the first usable one is taken.
    static func address(of element: SafeXML.Element, relativeTo base: URL) throws(EngineError) -> URL {
        var failure: EngineError?
        for child in element.all("BaseURL") {
            do throws(EngineError) { return try resolve(child.text, relativeTo: base) } catch { failure = failure ?? error }
        }
        if let failure { throw failure }
        return base
    }

    /// The name of the system when any of the elements has a `ContentProtection`. Several usually
    /// describe the same key; the first one with a known name is used.
    static func protection(_ elements: [SafeXML.Element]) -> String? {
        let names = elements.flatMap { $0.all("ContentProtection") }.map { DRMSystem.name($0.value("schemeIdUri") ?? "") }
        return names.first { $0 != "unknown system" } ?? names.first
    }

    /// Parts kept in another document are not fetched, and leaving them out would lose video.
    static func refuseRemote(_ element: SafeXML.Element) throws(EngineError) {
        if element.remote != nil { throw .manifestInvalid("parts of it are kept in another file") }
    }

    static func label(_ text: String?) -> String? {
        guard let text else { return nil }
        let clean = String(String.UnicodeScalarView(text.unicodeScalars.filter { $0.properties.generalCategory != .control }))
            .trimmingCharacters(in: .whitespaces).prefix(100)
        return clean.isEmpty ? nil : String(clean)
    }

    static func language(_ text: String?) -> String? {
        guard let text, (1...35).contains(text.utf8.count), text.lowercased() != "und",
              text.utf8.allSatisfy({ (65...90).contains($0) || (97...122).contains($0) || (48...57).contains($0) || $0 == UInt8(ascii: "-") }) else { return nil }
        return text
    }
}

struct DASHPeriod: Sendable {
    /// Seconds.
    var start: Double
    var duration: Double?
    /// In the order of the manifest.
    var tracks: [DASHTrack] = []
    /// Subtitles that are not plain WebVTT.
    var otherSubtitles: [String] = []

    fileprivate mutating func add(_ set: SafeXML.Element, index: Int, in period: SafeXML.Element, base: URL, manifest: URL, protection: String?) throws(EngineError) {
        guard Self.isUsable(set) else { return }
        let base = try MPD.address(of: set, relativeTo: base)
        for element in set.all("Representation") where Self.isUsable(element) {
            func value(_ name: String) -> String? { element.value(name) ?? set.value(name) }
            let codecs = (value("codecs") ?? "").split(separator: ",").prefix(16).map { String($0.trimmingCharacters(in: .whitespaces).prefix(64)) }.filter { !$0.isEmpty }
            let language = MPD.language(value("lang"))
            let label = MPD.label((element.child("Label") ?? set.child("Label"))?.text)
            let content: DASHTrack.Content
            switch DASHTrack.content(type: value("contentType"), mime: value("mimeType"), codecs: codecs) {
            case .ignored: continue
            case .otherSubtitle:
                let name = label ?? language ?? "?"
                if !otherSubtitles.contains(name) { otherSubtitles.append(name) }
                continue
            case .content(let found): content = found
            }
            let levels = [period, set, element]
            let own = try MPD.address(of: element, relativeTo: base)
            tracks.append(DASHTrack(
                id: element.value("id") ?? "", set: index, content: content, codecs: codecs, bandwidth: Self.integer(element.value("bandwidth"), upTo: 100_000_000_000),
                width: Self.integer(value("width"), upTo: 100_000), height: Self.integer(value("height"), upTo: 100_000), frameRate: Self.rate(value("frameRate")),
                language: language, label: label, roles: set.all("Role").compactMap { MPD.label($0.value("value"))?.lowercased() },
                isAlternative: !set.all("Accessibility").isEmpty, channels: Self.channels(element.all("AudioChannelConfiguration") + set.all("AudioChannelConfiguration")),
                samplingRate: value("audioSamplingRate").flatMap { MPD.number($0) },
                protection: protection ?? MPD.protection([set, element]), base: own, manifest: manifest, addressing: DASHAddressing(levels)))
        }
    }

    /// Players must leave out what has an essential property they do not know. Fast-forward pictures
    /// and tiles are marked like that.
    private static func isUsable(_ element: SafeXML.Element) -> Bool {
        element.all("EssentialProperty").allSatisfy { ($0.value("schemeIdUri") ?? "").lowercased().hasPrefix("urn:mpeg:mpegb:cicp:") }
            // One layer of a scalable video cannot be played without the others.
            && element.value("dependencyId") == nil
    }

    private static func integer(_ text: String?, upTo limit: Int64) -> Int? {
        text.flatMap { MPD.number($0) }.flatMap { (1...limit).contains($0) ? Int($0) : nil }
    }

    /// `25` or `30000/1001`.
    private static func rate(_ text: String?) -> Double? {
        guard let parts = text?.split(separator: "/").map({ Double($0) }), (1...2).contains(parts.count), let top = parts[0],
              let bottom = parts.count == 2 ? parts[1] : 1, bottom > 0 else { return nil }
        let rate = top / bottom
        return rate > 0 && rate < 1000 ? rate : nil
    }

    private static func channels(_ elements: [SafeXML.Element]) -> Int? {
        for element in elements {
            let scheme = (element.value("schemeIdUri") ?? "").lowercased()
            let value = element.value("value") ?? ""
            if scheme.contains("23003:3") || scheme.contains("cicp:channelconfiguration") {
                // ISO/IEC 23001-8, table 8.
                if let number = MPD.number(value) { return [1: 1, 2: 2, 3: 3, 4: 4, 5: 5, 6: 6, 7: 8, 11: 7, 12: 8, 13: 24, 14: 8][number] }
            } else if scheme.contains("dolby") {
                // One bit for each speaker; some stand for a pair.
                if let mask = UInt16(value, radix: 16), mask != 0 { return mask.nonzeroBitCount + (mask & 0x0674).nonzeroBitCount }
            }
        }
        return nil
    }
}

/// One `Representation` with everything it takes over from its adaptation set and period.
struct DASHTrack: Sendable {
    enum Container: Sendable, Equatable { case mp4, webM, transportStream }
    enum Content: Sendable, Equatable {
        case video(Container)
        case audio(Container)
        case webVTT
    }
    enum Found { case content(Content), otherSubtitle, ignored }

    var id: String
    /// Place of its adaptation set in the period.
    var set: Int
    var content: Content
    var codecs: [String]
    var bandwidth: Int?
    var width: Int?
    var height: Int?
    var frameRate: Double?
    var language: String?
    var label: String?
    var roles: [String]
    /// For people who hear or see less.
    var isAlternative: Bool
    var channels: Int?
    var samplingRate: Int64?
    /// Name of the copy protection.
    var protection: String?
    var base: URL
    var manifest: URL
    var addressing: DASHAddressing

    var kind: MediaTrackKind {
        switch content {
        case .video: .video
        case .audio: .audio
        case .webVTT: .subtitle
        }
    }

    var isWebM: Bool { content == .video(.webM) || content == .audio(.webM) }

    var fileExtension: String {
        switch content {
        case .video(.mp4): "mp4"
        case .audio(.mp4): "m4a"
        case .video(.webM), .audio(.webM): "webm"
        case .video(.transportStream), .audio(.transportStream): "ts"
        case .webVTT: "vtt"
        }
    }

    /// Sound in the same pieces as the picture.
    var hasSoundCodec: Bool {
        codecs.contains { codec in ["mp4a", "ac-3", "ec-3", "ac-4", "opus", "flac", "alac", "mp3", "vorbis"].contains { codec.lowercased().hasPrefix($0) } }
    }

    static func content(type: String?, mime: String?, codecs: [String]) -> Found {
        let mime = (mime ?? "").split(separator: ";").first.map { $0.trimmingCharacters(in: .whitespaces).lowercased() } ?? ""
        let isText = codecs.first.map { codec in ["stpp", "wvtt", "tx3g"].contains { codec.lowercased().hasPrefix($0) } } ?? false
        if mime == "text/vtt" { return .content(.webVTT) }
        if isText || mime.contains("ttml") || mime.hasPrefix("text/") || type == "text" { return .otherSubtitle }
        let parts = mime.split(separator: "/")
        let container: Container
        switch parts.last ?? "mp4" {
        case "mp4", "iso.segment", "x-m4v", "x-m4a": container = .mp4
        case "webm", "x-matroska": container = .webM
        case "mp2t": container = .transportStream
        default: return .ignored
        }
        switch type ?? parts.first.map(String.init) {
        case "video": return .content(.video(container))
        case "audio": return .content(.audio(container))
        default: return .ignored
        }
    }
}

extension SafeXML.Element {
    /// Without a prefix, also when that was never declared.
    var localName: Substring { name.split(separator: ":").last ?? "" }

    func all(_ name: String) -> [SafeXML.Element] { children.filter { $0.localName == name } }
    func child(_ name: String) -> SafeXML.Element? { children.first { $0.localName == name } }
    func value(_ name: String) -> String? { attribute(name) }

    /// Where an XLink says the content of this element is.
    fileprivate var remote: String? {
        attributes.first { $0.name == "xlink:href" || ($0.name == "href" && $0.namespace.contains("xlink")) }?.value
    }
    /// A link that stands for "nothing here".
    fileprivate var isRemoteNothing: Bool { remote == "urn:mpeg:dash:resolve-to-zero:2013" }
}
