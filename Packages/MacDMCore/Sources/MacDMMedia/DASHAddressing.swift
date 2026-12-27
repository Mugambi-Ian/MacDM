import Foundation
import MacDMFeeds
import MacDMModels

/// How a representation says where its pieces are. Worked out only for the tracks that are wanted.
struct DASHAddressing: Sendable {
    enum Kind: String, Sendable, CaseIterable { case template = "SegmentTemplate", list = "SegmentList", base = "SegmentBase" }

    var kind: Kind
    /// The elements of that kind from the representation up to the period: the first one that says
    /// something counts.
    private let elements: [SafeXML.Element]

    /// `levels` go from the period down.
    init(_ levels: [SafeXML.Element]) {
        let inwards = levels.reversed()
        kind = inwards.lazy.compactMap { level in Kind.allCases.first { level.child($0.rawValue) != nil } }.first ?? .base
        elements = inwards.compactMap { [kind] in $0.child(kind.rawValue) }
    }

    fileprivate func value(_ name: String) -> String? { elements.lazy.compactMap { $0.value(name) }.first }
    fileprivate func child(_ name: String) -> SafeXML.Element? { elements.lazy.compactMap { $0.child(name) }.first }
    fileprivate func children(_ name: String) -> [SafeXML.Element] { elements.lazy.map { $0.all(name) }.first { !$0.isEmpty } ?? [] }
    fileprivate func refuseRemote() throws(EngineError) {
        for element in elements { try MPD.refuseRemote(element) }
    }
}

struct DASHSegment: Sendable, Equatable {
    var url: URL
    var range: Range<Int64>?
    /// Seconds.
    var duration: Double
    /// A short last piece that was only calculated and may not exist.
    var isOptional = false
}

struct DASHSegments: Sendable {
    var initialization: DASHSegment?
    /// One without a range is a whole file.
    var media: [DASHSegment]
    /// The media is one file of unknown size.
    var isWholeFile = false
    /// Numbers, times, and ranges: tells whether a manifest read later describes the same pieces.
    /// Addresses are left out, because they may be renewed.
    var fingerprint = Fingerprint()

    var duration: Double { media.reduce(0) { $0 + $1.duration } }
}

/// FNV-1a. Not for protection against anybody.
struct Fingerprint: Sendable, Equatable {
    private var hash: UInt64 = 0xCBF2_9CE4_8422_2325

    mutating func add(_ number: Int64) {
        withUnsafeBytes(of: number.littleEndian) { bytes in for byte in bytes { add(byte) } }
    }
    mutating func add(_ text: String) {
        for byte in text.utf8 { add(byte) }
        add(UInt8(0))
    }
    private mutating func add(_ byte: UInt8) { hash = (hash ^ UInt64(byte)) &* 0x100_0000_01B3 }

    /// Exact in JSON everywhere.
    var value: Int { Int(hash & (1 << 52 - 1)) }
}

extension DASHTrack {
    /// All addresses of one track together. A long template repeated for every piece could otherwise
    /// fill the memory.
    static let maximumAddressBytes = 64 << 20

    /// Every piece in one period. `isLast`: what lies beyond the end is not in the next period.
    func segments(in period: DASHPeriod, isLast: Bool) throws(EngineError) -> DASHSegments {
        try addressing.refuseRemote()
        var result: DASHSegments = switch addressing.kind {
        case .template: try templateSegments(period, isLast: isLast)
        case .list: try listSegments(period)
        case .base: try wholeFile(period)
        }
        guard !result.media.isEmpty else { throw .manifestInvalid("it has no pieces") }
        guard result.duration <= MediaLimits.duration else { throw .manifestInvalid("it is too long") }
        for segment in [result.initialization].compactMap(\.self) + result.media {
            // Without any address, everything would lead back to the manifest.
            guard segment.url != manifest else { throw .manifestInvalid("a track without an address") }
            result.fingerprint.add(segment.range?.lowerBound ?? -1)
            result.fingerprint.add(segment.range?.upperBound ?? -1)
        }
        return result
    }

    private func number(_ name: String, or standard: Int64, in range: ClosedRange<Int64>) throws(EngineError) -> Int64 {
        guard let text = addressing.value(name) else { return standard }
        guard let number = MPD.number(text), range.contains(number) else { throw .manifestInvalid("an invalid \(name)") }
        return number
    }

    private func timescale() throws(EngineError) -> Int64 { try number("timescale", or: 1, in: 1...Int64(UInt32.max)) }

    /// The `Initialization` element, for all three kinds.
    private func namedInitialization() throws(EngineError) -> DASHSegment? {
        guard let element = addressing.child("Initialization") else { return nil }
        let range: Range<Int64>? = if let text = element.value("range") { try MPD.range(text) } else { nil }
        let url = try MPD.resolve(element.value("sourceURL") ?? "", relativeTo: base)
        return DASHSegment(url: url, range: range, duration: 0)
    }

    // MARK: SegmentBase

    private func wholeFile(_ period: DASHPeriod) throws(EngineError) -> DASHSegments {
        // Usually the first bytes of the same file.
        var initialization = try namedInitialization()
        if initialization?.url == base { initialization = nil }
        return DASHSegments(initialization: initialization, media: [DASHSegment(url: base, duration: period.duration ?? 0)], isWholeFile: true)
    }

    // MARK: SegmentList

    private func listSegments(_ period: DASHPeriod) throws(EngineError) -> DASHSegments {
        let elements = addressing.children("SegmentURL")
        guard elements.count <= MediaLimits.pieces else { throw .manifestInvalid("it has too many pieces") }
        let timescale = Double(try timescale())
        var durations: [Double] = []
        if let timeline = addressing.child("SegmentTimeline") {
            durations = try times(timeline, period, isLast: true).map { Double($0.duration) / timescale }
        } else if addressing.value("duration") != nil {
            let length = Double(try number("duration", or: 1, in: 1...(1 << 53))) / timescale
            durations = elements.indices.map { index in
                // The last one is shorter.
                guard let whole = period.duration, index == elements.count - 1 else { return length }
                return min(length, max(0, whole - length * Double(index)))
            }
        }
        var result = DASHSegments(initialization: try namedInitialization(), media: [])
        var bytes = 0
        for (index, element) in elements.enumerated() {
            let range: Range<Int64>? = if let text = element.value("mediaRange") { try MPD.range(text) } else { nil }
            let url = try MPD.resolve(element.value("media") ?? "", relativeTo: base)
            bytes += url.absoluteString.utf8.count
            guard bytes <= Self.maximumAddressBytes else { throw .manifestInvalid("its addresses are too long") }
            let duration = index < durations.count ? durations[index] : (period.duration ?? 0) / Double(elements.count)
            result.media.append(DASHSegment(url: url, range: range, duration: duration))
        }
        return result
    }

    // MARK: SegmentTemplate

    private func templateSegments(_ period: DASHPeriod, isLast: Bool) throws(EngineError) -> DASHSegments {
        guard let text = addressing.value("media") else { throw .manifestInvalid("a template without addresses") }
        let media = try AddressTemplate(text)
        let timescale = try timescale()
        let first = try number("startNumber", or: 1, in: 0...(1 << 53))
        var result = DASHSegments(initialization: try namedInitialization(), media: [])
        if let text = addressing.value("initialization") {
            let template = try AddressTemplate(text)
            guard !template.dependsOnPiece else { throw .manifestInvalid("an initialisation segment for every piece") }
            result.initialization = DASHSegment(url: try MPD.resolve(template.address(id: id, bandwidth: bandwidth), relativeTo: base), duration: 0)
        }

        var times: [(start: Int64, duration: Int64)]
        var isLastOptional = false
        if let timeline = addressing.child("SegmentTimeline") {
            times = try self.times(timeline, period, isLast: isLast)
        } else if addressing.value("duration") != nil {
            let length = try number("duration", or: 1, in: 1...(1 << 53))
            guard let whole = period.duration else { throw .manifestInvalid("it does not say how long it is") }
            let offset = try number("presentationTimeOffset", or: 0, in: 0...(1 << 53))
            let exact = whole * Double(timescale) / Double(length)
            // Durations are rounded when they are written down.
            let count = max(1, (exact - 1e-6).rounded(.up))
            guard count <= Double(MediaLimits.pieces) else { throw .manifestInvalid("it has too many pieces") }
            times = (0..<Int64(count)).map { (offset + $0 * length, length) }
            let rest = exact - (count - 1)
            times[times.count - 1].duration = max(1, min(length, Int64(rest * Double(length))))
            // The sound is often a little longer than the picture, and the manifest gives the longer
            // of the two: then the last calculated piece of the other one does not exist.
            let seconds = rest * Double(length) / Double(timescale)
            isLastOptional = count > 1 && seconds <= min(0.5, Double(length) / Double(timescale) / 4)
        } else {
            guard media.dependsOnPiece == false || period.duration != nil else { throw .manifestInvalid("it does not say how long it is") }
            times = [(try number("presentationTimeOffset", or: 0, in: 0...(1 << 53)), Int64((period.duration ?? 0) * Double(timescale)))]
        }
        if addressing.value("endNumber") != nil {
            let last = try number("endNumber", or: 0, in: 0...(1 << 54))
            guard last >= first else { throw .manifestInvalid("an invalid endNumber") }
            if last - first + 1 < Int64(times.count) {
                times.removeLast(times.count - Int(last - first + 1))
                isLastOptional = false
            }
        }

        result.media.reserveCapacity(times.count)
        for (index, time) in times.enumerated() {
            let number = first + Int64(index)
            let url = try MPD.resolve(media.address(id: id, bandwidth: bandwidth, number: number, time: time.start), relativeTo: base)
            if index == 0, url.absoluteString.utf8.count * times.count > Self.maximumAddressBytes { throw .manifestInvalid("its addresses are too long") }
            result.media.append(DASHSegment(url: url, duration: Double(time.duration) / Double(timescale), isOptional: isLastOptional && index == times.count - 1))
            result.fingerprint.add(number)
            result.fingerprint.add(time.start)
        }
        return result
    }

    /// `S` elements with their repeats, in units of the timescale.
    private func times(_ timeline: SafeXML.Element, _ period: DASHPeriod, isLast: Bool) throws(EngineError) -> [(start: Int64, duration: Int64)] {
        let limit: Int64 = 1 << 62
        let offset = try number("presentationTimeOffset", or: 0, in: 0...limit)
        let timescale = Double(try timescale())
        /// Where the period ends, on the media's own clock.
        let end = period.duration.map { Double(offset) + $0 * timescale }
        let entries = timeline.all("S")
        var result: [(start: Int64, duration: Int64)] = []
        var clock: Int64 = 0
        for (index, entry) in entries.enumerated() {
            if let text = entry.value("t") {
                guard let start = MPD.number(text), start <= limit else { throw .manifestInvalid("an invalid timeline") }
                clock = start
            }
            guard let duration = entry.value("d").flatMap({ MPD.number($0) }), (1...limit).contains(duration) else { throw .manifestInvalid("an invalid timeline") }
            var count: Int64 = 1
            if let text = entry.value("r")?.trimmingCharacters(in: .whitespaces) {
                if text.hasPrefix("-") {
                    // Until the next entry, or the end.
                    let next = index + 1 < entries.count ? entries[index + 1].value("t").flatMap { MPD.number($0) }.map(Double.init) : end
                    guard let next else { throw .manifestInvalid("a timeline without an end") }
                    let repeats = ((next - Double(clock)) / Double(duration) - 1e-6).rounded(.up)
                    guard repeats <= Double(MediaLimits.pieces) else { throw .manifestInvalid("it has too many pieces") }
                    count = max(1, Int64(repeats))
                } else {
                    guard let repeats = MPD.number(text), repeats < Int64(MediaLimits.pieces) else { throw .manifestInvalid("it has too many pieces") }
                    count = repeats + 1
                }
            }
            guard Int64(result.count) + count <= Int64(MediaLimits.pieces) else { throw .manifestInvalid("it has too many pieces") }
            for _ in 0..<count {
                result.append((clock, duration))
                let (next, isTooBig) = clock.addingReportingOverflow(duration)
                guard !isTooBig, next <= limit else { throw .manifestInvalid("an invalid timeline") }
                clock = next
            }
        }
        // The next period has its own pieces for what follows.
        if !isLast, let end, let beyond = result.firstIndex(where: { Double($0.start) >= end - timescale / 1000 }) { result.removeSubrange(beyond...) }
        return result
    }
}

/// `$Number%05d$` and its like (ISO/IEC 23009-1, table 16).
struct AddressTemplate: Sendable {
    private enum Name: Sendable { case id, bandwidth, number, time }
    private enum Part: Sendable {
        case text(String)
        case value(Name, width: Int)
    }

    static let maximumWidth = 32
    private var parts: [Part] = []

    init(_ text: String) throws(EngineError) {
        guard text.utf8.count <= MediaLimits.addressLength else { throw .manifestInvalid("an address that cannot be read") }
        let pieces = text.split(separator: "$", omittingEmptySubsequences: false)
        // Every second piece is between two signs.
        guard pieces.count % 2 == 1 else { throw .manifestInvalid("a template that does not end") }
        for (index, piece) in pieces.enumerated() {
            if index % 2 == 0 {
                if !piece.isEmpty { parts.append(.text(String(piece))) }
            } else if piece.isEmpty {
                parts.append(.text("$"))
            } else {
                parts.append(try Self.identifier(piece))
            }
        }
    }

    private static func identifier(_ text: Substring) throws(EngineError) -> Part {
        let halves = text.split(separator: "%", maxSplits: 1, omittingEmptySubsequences: false)
        let name: Name
        switch halves[0] {
        case "RepresentationID" where halves.count == 1: name = .id
        case "Bandwidth": name = .bandwidth
        case "Number": name = .number
        case "Time": name = .time
        default: throw .manifestInvalid("an unknown template: \(text.prefix(40))")
        }
        guard halves.count == 2 else { return .value(name, width: 1) }
        guard halves[1].hasPrefix("0"), halves[1].hasSuffix("d"), let width = MPD.number(halves[1].dropLast()), width <= maximumWidth else {
            throw .manifestInvalid("an unknown template: \(text.prefix(40))")
        }
        return .value(name, width: Int(width))
    }

    var dependsOnPiece: Bool {
        parts.contains { if case .value(let name, _) = $0 { name == .number || name == .time } else { false } }
    }

    func address(id: String, bandwidth: Int?, number: Int64 = 0, time: Int64 = 0) -> String {
        var result = ""
        for part in parts {
            switch part {
            case .text(let text): result += text
            case .value(.id, _): result += id
            case .value(.bandwidth, let width): result += Self.padded(Int64(bandwidth ?? 0), width)
            case .value(.number, let width): result += Self.padded(number, width)
            case .value(.time, let width): result += Self.padded(time, width)
            }
        }
        return result
    }

    private static func padded(_ number: Int64, _ width: Int) -> String {
        let digits = String(number)
        return String(repeating: "0", count: max(0, width - digits.count)) + digits
    }
}
