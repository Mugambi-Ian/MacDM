import Foundation

public enum URLExtraction {
    /// Every `http` or `https` URL in free text, in order, without repeats. Bare host names such as
    /// `example.com` are ignored: only text that spells out the scheme counts.
    public static func urls(in text: String) -> [URL] {
        guard let detector = try? NSDataDetector(types: NSTextCheckingResult.CheckingType.link.rawValue) else { return [] }
        var seen = Set<String>()
        var result: [URL] = []
        for match in detector.matches(in: text, range: NSRange(text.startIndex..., in: text)) {
            guard let range = Range(match.range, in: text) else { continue }
            let raw = trimmingTrailingPunctuation(text[range])
            guard let url = URL(string: raw), url.isWebURL, seen.insert(url.absoluteString).inserted else { continue }
            result.append(url)
        }
        return result
    }

    private static func trimmingTrailingPunctuation(_ text: Substring) -> String {
        let pairs: [Character: Character] = [")": "(", "]": "[", "}": "{", ">": "<"]
        var text = text
        while let last = text.last {
            if ".,;:!?'\"»”’".contains(last) {
                text.removeLast()
            } else if let opener = pairs[last],
                      text.count(where: { $0 == last }) > text.count(where: { $0 == opener }) {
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
