import Foundation

public enum URLExtraction {
    /// The longest link that is looked at. Longer ones are ignored whole, never cut.
    public static let maximumLength = 65_536

    /// What can be downloaded: the web links of `urls(in:)`, and magnet links, in order.
    public static func links(in text: String) -> [URL] { urls(in: text, magnets: true) }

    /// Every `http` or `https` URL in free text, in order, without repeats. Bare host names such as
    /// `example.com` are ignored: only text that spells out the scheme counts.
    ///
    /// A link runs to the next white space, quotation mark, angle bracket or control character.
    /// `NSDataDetector` is not used: it cuts long links, and signed links are long.
    public static func urls(in text: String) -> [URL] { urls(in: text, magnets: false) }

    private static func urls(in text: String, magnets: Bool) -> [URL] {
        var seen = Set<String>()
        var result: [URL] = []
        for word in text.split(whereSeparator: isBoundary) {
            // The addresses inside a magnet link are its trackers, not downloads.
            if let magnet = magnet(in: word) {
                if magnets, magnet.utf8.count <= maximumLength, let url = URL(string: trimmingTrailingPunctuation(magnet)),
                   seen.insert(url.absoluteString).inserted { result.append(url) }
                continue
            }
            for candidate in candidates(in: word) where candidate.utf8.count <= maximumLength {
                let raw = trimmingTrailingPunctuation(candidate)
                guard let url = URL(string: raw), url.isWebURL, seen.insert(url.absoluteString).inserted else { continue }
                result.append(url)
            }
        }
        return result
    }

    /// A magnet link that starts a word and names a torrent.
    private static func magnet(in word: Substring) -> Substring? {
        guard let match = word.firstMatch(of: /magnet:\?/.ignoresCase()) else { return nil }
        let start = match.range.lowerBound
        if start > word.startIndex, word[word.index(before: start)].isLetter || word[word.index(before: start)].isNumber { return nil }
        let link = word[start...]
        // Text such as `?next=magnet:?…` belongs to the web link it stands in.
        guard word[..<start].firstMatch(of: /https?:\/\//.ignoresCase()) == nil else { return nil }
        return link.lowercased().contains("xt=urn:bt") ? link : nil
    }

    private static func isBoundary(_ character: Character) -> Bool {
        character.isWhitespace || "\"<>`“”«»„".contains(character)
            || character.unicodeScalars.contains { $0.value < 0x20 || $0.value == 0x7F }
    }

    /// The links in one run of text: from the first scheme that starts a word, and from each later one
    /// that follows a separator. A scheme inside a path or query (`?next=https://…`) is part of the link.
    private static func candidates(in word: Substring) -> [Substring] {
        var starts: [Substring.Index] = []
        var from = word.startIndex
        while let match = word[from...].firstMatch(of: /https?:\/\//.ignoresCase()) {
            let start = match.range.lowerBound
            let before = start > word.startIndex ? word[word.index(before: start)] : nil
            let startsHere = if starts.isEmpty { before.map { !$0.isLetter && !$0.isNumber } ?? true }
                             else { before.map { ",;|".contains($0) } ?? true }
            if startsHere { starts.append(start) }
            from = match.range.upperBound
        }
        return starts.indices.map { index in
            word[starts[index]..<(index + 1 < starts.count ? starts[index + 1] : word.endIndex)]
        }
    }

    private static func trimmingTrailingPunctuation(_ text: Substring) -> String {
        let pairs: [Character: Character] = [")": "(", "]": "[", "}": "{"]
        var surplus: [Character: Int] = [:]
        for (closer, opener) in pairs {
            surplus[closer] = text.count { $0 == closer } - text.count { $0 == opener }
        }
        var text = text
        while let last = text.last {
            if ".,;:!?'’|".contains(last) {
                text.removeLast()
            } else if let extra = surplus[last], extra > 0 {
                surplus[last] = extra - 1
                text.removeLast()
            } else {
                break
            }
        }
        return String(text)
    }
}

extension URL {
    /// True for `http` and `https` URLs with a host.
    public var isWebURL: Bool {
        guard let scheme = scheme?.lowercased(), scheme == "http" || scheme == "https" else { return false }
        return host()?.isEmpty == false
    }

    /// Removes `user:password@` and returns it as a Basic `Authorization` value.
    public func separatingUserInfo() -> (url: URL, authorization: String?) {
        guard var parts = URLComponents(url: self, resolvingAgainstBaseURL: true),
              parts.user != nil || parts.password != nil else { return (self, nil) }
        let credentials = "\(parts.user ?? ""):\(parts.password ?? "")"
        parts.user = nil
        parts.password = nil
        guard let clean = parts.url else { return (self, nil) }
        return (clean, "Basic " + Data(credentials.utf8).base64EncodedString())
    }

    /// Scheme, host, port, and path only: the form allowed in reports, commands, and diagnostics.
    public var redacted: String {
        guard var parts = URLComponents(url: self, resolvingAgainstBaseURL: true) else { return "<url>" }
        parts.user = nil
        parts.password = nil
        parts.query = nil
        parts.fragment = nil
        return parts.string ?? "<url>"
    }
}
