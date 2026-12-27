import Foundation
import MacDMModels

/// A parsed `macdm://` link (spec/07 section 7.1). Any web page can invoke the scheme, so everything
/// in it is untrusted: parsing is pure, bounded, and never adds a download by itself.
enum MacDMLink: Equatable {
    case show(Job.ID?)
    case add(urls: [URL], referrer: URL?, name: String?)

    static let scheme = "macdm"
    static let maximumLinkBytes = 65_536
    static let maximumValueBytes = 8_192
    static let maximumURLs = 200
    static let maximumNameBytes = 1_024

    /// nil for anything that is not a well-formed, acceptable link. Unknown parameters, among them
    /// any cookie or authorization, are ignored; an unacceptable known parameter rejects the link.
    static func parse(_ link: URL) -> MacDMLink? {
        let text = link.absoluteString
        guard text.utf8.count <= maximumLinkBytes,
              let parts = URLComponents(string: text),
              parts.scheme?.lowercased() == scheme,
              parts.user == nil, parts.password == nil, parts.port == nil,
              parts.path.isEmpty || parts.path == "/"
        else { return nil }
        let items = parts.percentEncodedQueryItems ?? []

        switch parts.host?.lowercased() {
        case "show":
            guard let item = items.first(where: { $0.name == "id" }) else { return .show(nil) }
            guard let value = item.value, let id = UUID(uuidString: value) else { return nil }
            return .show(id)
        case "add":
            return add(items)
        default:
            return nil
        }
    }

    private static func add(_ items: [URLQueryItem]) -> MacDMLink? {
        var urls: [URL] = []
        var referrer: URL?
        var name: String?
        var count = 0
        for item in items where ["url", "referrer", "name"].contains(item.name) {
            // Decoded exactly once; `+` stays `+`.
            guard let value = item.value?.removingPercentEncoding else { return nil }
            switch item.name {
            case "url":
                count += 1
                guard count <= maximumURLs, let url = target(value) else { return nil }
                urls.append(url)
            case "referrer" where referrer == nil && !value.isEmpty:
                guard let url = target(value), url.isWebURL else { return nil }
                referrer = url
            case "name" where name == nil && !value.isEmpty:
                guard value.utf8.count <= maximumNameBytes, !value.unicodeScalars.contains(where: isUnsafeInName)
                else { return nil }
                name = FileName.sanitise(value)
            default:
                break
            }
        }
        urls = LinkInput.unique(urls)
        guard !urls.isEmpty else { return nil }
        return .add(urls: urls, referrer: referrer, name: urls.count == 1 ? name : nil)
    }

    /// The one rule for a download address handed over by another program: `http`, `https`, or a
    /// magnet link, without credentials, spaces, or control characters. Shared with the App Intents.
    static func target(_ text: String) -> URL? {
        guard !text.isEmpty, text.utf8.count <= maximumValueBytes,
              !text.unicodeScalars.contains(where: isUnsafeInAddress),
              let url = URL(string: text), url.absoluteString.utf8.count <= maximumValueBytes
        else { return nil }
        let lowered = text.lowercased()
        if lowered.hasPrefix("magnet:?") {
            return lowered.contains("xt=urn:") ? url : nil
        }
        for prefix in ["http://", "https://"] where lowered.hasPrefix(prefix) {
            // Looked at before parsing, so that no parser quirk can hide a user name or move the host.
            let authority = lowered.dropFirst(prefix.count).prefix { !"/?#".contains($0) }
            guard !authority.contains("@"), !authority.contains("\\"), url.isWebURL,
                  url.user() == nil, url.password() == nil,
                  let host = url.host(percentEncoded: false), !host.isEmpty,
                  !host.unicodeScalars.contains(where: { isUnsafeInAddress($0) || "%@/\\?#".unicodeScalars.contains($0) }),
                  url.port.map({ (1...65_535).contains($0) }) ?? true
            else { return nil }
            return url
        }
        return nil
    }

    private static func isUnsafeInAddress(_ scalar: Unicode.Scalar) -> Bool {
        if scalar.properties.isWhitespace { return true }
        return switch scalar.properties.generalCategory {
        case .control, .format, .lineSeparator, .paragraphSeparator: true
        default: false
        }
    }

    /// Names keep spaces and the joiners inside emoji.
    private static func isUnsafeInName(_ scalar: Unicode.Scalar) -> Bool {
        switch scalar {
        case "\u{202A}"..."\u{202E}", "\u{2066}"..."\u{2069}", "\u{2028}", "\u{2029}": true
        default: scalar.properties.generalCategory == .control
        }
    }
}
