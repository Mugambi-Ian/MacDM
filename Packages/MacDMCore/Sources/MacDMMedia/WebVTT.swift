import Foundation

/// Joins the WebVTT pieces of a subtitle track into one file. ffmpeg reads such pieces too, but
/// ignores `X-TIMESTAMP-MAP` and repeats cues that span two pieces.
struct WebVTTJoiner {
    private struct Cue: Hashable {
        /// Milliseconds.
        var start: Int
        var end: Int
        var settings: String
        var text: String
    }

    private var header: [String] = []
    private var cues: [Cue] = []
    private var seen = Set<Cue>()
    /// The first piece's map: that point is where the stream begins.
    private var origin: (local: Int, ticks: Int64)?
    private var isFirst = true

    /// False when `data` is not WebVTT. `offset`, in milliseconds, is where its part of the stream begins.
    mutating func add(_ data: Data, offset: Int = 0) -> Bool {
        let text = String(decoding: data.starts(with: [0xEF, 0xBB, 0xBF]) ? data.dropFirst(3) : data, as: UTF8.self)
            .replacingOccurrences(of: "\r\n", with: "\n").replacingOccurrences(of: "\r", with: "\n")
        guard text.hasPrefix("WEBVTT") else { return false }
        var shift = offset
        for (index, block) in Self.blocks(text).enumerated() {
            if index == 0 {
                if let map = block.lazy.compactMap(Self.map).first {
                    let first = origin ?? map
                    origin = first
                    // The transport stream clock has 33 bits and may start over.
                    var ticks = (map.ticks - first.ticks) % (1 << 33)
                    if ticks > 1 << 32 { ticks -= 1 << 33 }
                    if ticks < -(1 << 32) { ticks += 1 << 33 }
                    shift = offset + Int(ticks / 90) - map.local + first.local
                }
                continue
            }
            guard let line = block.prefix(2).firstIndex(where: { $0.contains("-->") }) else {
                if isFirst, let name = block.first, name.hasPrefix("STYLE") || name.hasPrefix("REGION") { header.append(block.joined(separator: "\n")) }
                continue
            }
            guard var cue = Self.cue(block[line], text: block[(line + 1)...]) else { continue }
            cue.start += shift
            cue.end += shift
            guard cue.end > 0, cue.end > cue.start else { continue }
            cue.start = max(0, cue.start)
            if seen.insert(cue).inserted { cues.append(cue) }
        }
        isFirst = false
        return true
    }

    var isEmpty: Bool { cues.isEmpty }

    var text: String {
        // Stable: cues that begin together keep their order.
        let sorted = cues.enumerated().sorted { ($0.element.start, $0.offset) < ($1.element.start, $1.offset) }.map(\.element)
        let body = sorted.map { "\(Self.format($0.start)) --> \(Self.format($0.end))\($0.settings.isEmpty ? "" : " " + $0.settings)\n\($0.text)" }
        return (["WEBVTT"] + header + body).joined(separator: "\n\n") + "\n"
    }

    // MARK: -

    private static func blocks(_ text: String) -> [[String]] {
        var result: [[String]] = []
        var block: [String] = []
        for line in text.split(separator: "\n", omittingEmptySubsequences: false) {
            if line.isEmpty {
                if !block.isEmpty { result.append(block) }
                block = []
            } else {
                block.append(String(line))
            }
        }
        if !block.isEmpty { result.append(block) }
        return result
    }

    private static func cue(_ line: String, text: ArraySlice<String>) -> Cue? {
        guard let arrow = line.range(of: "-->") else { return nil }
        let rest = line[arrow.upperBound...].split(maxSplits: 1, whereSeparator: \.isWhitespace)
        guard let start = time(line[..<arrow.lowerBound].trimmingCharacters(in: .whitespaces)), let last = rest.first, let end = time(String(last)) else { return nil }
        return Cue(start: start, end: end, settings: rest.count > 1 ? String(rest[1]) : "", text: text.joined(separator: "\n"))
    }

    /// `X-TIMESTAMP-MAP=LOCAL:00:00:00.000,MPEGTS:900000`, in either order.
    private static func map(_ line: String) -> (local: Int, ticks: Int64)? {
        guard line.hasPrefix("X-TIMESTAMP-MAP=") else { return nil }
        var local: Int?
        var ticks: Int64?
        for part in line.dropFirst(16).split(separator: ",") {
            let text = part.trimmingCharacters(in: .whitespaces)
            if text.hasPrefix("LOCAL:") { local = time(String(text.dropFirst(6))) }
            if text.hasPrefix("MPEGTS:") { ticks = Int64(text.dropFirst(7)).flatMap { (0..<(1 << 34)).contains($0) ? $0 : nil } }
        }
        return local.flatMap { local in ticks.map { (local, $0) } }
    }

    /// `[HH:]MM:SS.mmm` in milliseconds.
    static func time(_ text: String) -> Int? {
        let parts = text.split(separator: ":", omittingEmptySubsequences: false)
        guard (2...3).contains(parts.count), let last = parts.last else { return nil }
        let seconds = last.split(separator: ".", omittingEmptySubsequences: false)
        guard seconds.count == 2, seconds[1].count == 3 else { return nil }
        var numbers: [Int] = []
        for part in parts.dropLast() + seconds {
            guard (1...6).contains(part.count), part.utf8.allSatisfy({ (48...57).contains($0) }), let number = Int(part) else { return nil }
            numbers.append(number)
        }
        if numbers.count == 3 { numbers.insert(0, at: 0) }
        return ((numbers[0] * 60 + numbers[1]) * 60 + numbers[2]) * 1000 + numbers[3]
    }

    private static func format(_ time: Int) -> String {
        String(format: "%02d:%02d:%02d.%03d", time / 3_600_000, time / 60_000 % 60, time / 1000 % 60, time % 1000)
    }
}
