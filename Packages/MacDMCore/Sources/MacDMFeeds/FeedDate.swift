import Foundation

/// The dates feeds actually send: RFC 822 with its many variations, and RFC 3339.
enum FeedDate {
    static func parse(_ text: String) -> Date? {
        let text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty, text.utf8.count <= 64 else { return nil }
        return rfc3339(text) ?? rfc822(text)
    }

    private static let months = ["jan", "feb", "mar", "apr", "may", "jun", "jul", "aug", "sep", "oct", "nov", "dec"]

    /// Minutes east of UTC.
    private static let zones = ["gmt": 0, "ut": 0, "utc": 0, "z": 0, "est": -300, "edt": -240, "cst": -360,
                                "cdt": -300, "mst": -420, "mdt": -360, "pst": -480, "pdt": -420, "bst": 60,
                                "cet": 60, "cest": 120]

    private static func rfc822(_ text: String) -> Date? {
        var words = text.split(whereSeparator: { $0 == " " || $0 == "," || $0 == "\t" || $0 == "-" && !text.contains(":") })
            .map(String.init)
        // The weekday is optional and often wrong.
        if let first = words.first, first.first?.isLetter == true, months.firstIndex(of: String(first.lowercased().prefix(3))) == nil {
            words.removeFirst()
        }
        // `01-Jan-2026` as one word.
        if let first = words.first, first.filter({ $0 == "-" }).count == 2 {
            words.replaceSubrange(0...0, with: first.split(separator: "-").map(String.init))
        }
        guard words.count >= 3, let day = Int(words[0]),
              let month = months.firstIndex(of: String(words[1].lowercased().prefix(3))),
              var year = Int(words[2]) else { return nil }
        if words[2].count <= 2 { year += year < 70 ? 2000 : 1900 }
        var time = [0, 0, 0]
        var offset = 0
        if words.count > 3 {
            let parts = words[3].split(separator: ":").map { Int($0) }
            guard parts.count >= 2, parts.count <= 3, !parts.contains(nil) else { return nil }
            for (index, part) in parts.enumerated() { time[index] = part ?? 0 }
        }
        if words.count > 4 { offset = zoneOffset(words[4]) }
        return date(year, month + 1, day, time[0], time[1], time[2], offset: offset)
    }

    private static func zoneOffset(_ zone: String) -> Int {
        let zone = zone.lowercased()
        if let named = zones[zone] { return named }
        guard let sign = zone.first, sign == "+" || sign == "-" else { return 0 }
        let digits = zone.dropFirst().filter { $0 != ":" }
        guard digits.count == 4, let value = Int(digits), value >= 0 else { return 0 }
        let minutes = value / 100 * 60 + value % 100
        return sign == "-" ? -minutes : minutes
    }

    /// `2026-01-02`, `2026-01-02T03:04:05.678+01:00`, and a space in place of the `T`.
    private static func rfc3339(_ text: String) -> Date? {
        let bytes = Array(text.utf8)
        func number(_ start: Int, _ count: Int) -> Int? {
            guard start + count <= bytes.count else { return nil }
            var value = 0
            for byte in bytes[start..<(start + count)] {
                guard byte >= 0x30, byte <= 0x39 else { return nil }
                value = value * 10 + Int(byte - 0x30)
            }
            return value
        }
        guard bytes.count >= 10, bytes[4] == UInt8(ascii: "-"), bytes[7] == UInt8(ascii: "-"),
              let year = number(0, 4), let month = number(5, 2), let day = number(8, 2) else { return nil }
        if bytes.count == 10 { return date(year, month, day, 0, 0, 0, offset: 0) }
        guard bytes.count >= 16, let hour = number(11, 2), let minute = number(14, 2) else { return nil }
        var index = 16
        var second = 0
        if index < bytes.count, bytes[index] == UInt8(ascii: ":") {
            guard let value = number(index + 1, 2) else { return nil }
            second = value
            index += 3
        }
        var fraction = 0.0
        if index < bytes.count, bytes[index] == UInt8(ascii: ".") {
            index += 1
            var scale = 0.1
            while index < bytes.count, bytes[index] >= 0x30, bytes[index] <= 0x39 {
                fraction += Double(bytes[index] - 0x30) * scale
                scale /= 10
                index += 1
            }
        }
        let zone = String(decoding: bytes[min(index, bytes.count)...], as: UTF8.self).trimmingCharacters(in: .whitespaces)
        return date(year, month, day, hour, minute, second, offset: zone.isEmpty ? 0 : zoneOffset(zone))?
            .addingTimeInterval(fraction)
    }

    private static func date(_ year: Int, _ month: Int, _ day: Int, _ hour: Int, _ minute: Int, _ second: Int, offset: Int) -> Date? {
        guard (1900...9999).contains(year), (1...12).contains(month), (1...31).contains(day),
              (0...23).contains(hour), (0...59).contains(minute), (0...60).contains(second) else { return nil }
        // Days since 1970 in the proleptic Gregorian calendar, counting years from March.
        let y = month <= 2 ? year - 1 : year
        let era = y / 400
        let yearOfEra = y - era * 400
        let dayOfYear = (153 * (month + (month > 2 ? -3 : 9)) + 2) / 5 + day - 1
        let dayOfEra = yearOfEra * 365 + yearOfEra / 4 - yearOfEra / 100 + dayOfYear
        let days = era * 146_097 + dayOfEra - 719_468
        let seconds = days * 86_400 + hour * 3600 + minute * 60 + second - offset * 60
        return Date(timeIntervalSince1970: TimeInterval(seconds))
    }
}
