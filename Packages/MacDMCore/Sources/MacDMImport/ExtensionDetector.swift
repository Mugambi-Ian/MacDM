import Foundation

/// Whether a profile has MacDM's extension folder loaded, from the profile's own list of extensions.
/// Only ever a hint: a browser saves that list when it likes, and anything unreadable is "not found".
public actor ExtensionDetector {
    public enum State: Sendable, Equatable {
        case notFound, loaded
        /// Loaded, but switched off in the browser.
        case turnedOff
    }

    static let fileLimit = 64 << 20
    private static let files = ["Preferences", "Secure Preferences"]

    private let finder: BrowserFinder
    /// The folder the owner chooses in "Load unpacked".
    private let folder: String
    /// Looked at again only when the file has changed.
    private var known: [String: (identity: ReadOnlyFile.Identity, state: State)] = [:]

    public init(supportDirectory: URL, extensionFolder: URL) {
        finder = BrowserFinder(supportDirectory: supportDirectory)
        folder = Self.comparable(extensionFolder.path(percentEncoded: false))
    }

    public nonisolated func browsers() -> [FoundBrowser] { finder.browsers() }

    public func state(of profile: BrowserProfile) -> State {
        let directory = finder.directory(of: profile)
        let states = Self.files.map { state(in: directory.appending(path: $0, directoryHint: .notDirectory).path(percentEncoded: false)) }
        return states.contains(.loaded) ? .loaded : states.contains(.turnedOff) ? .turnedOff : .notFound
    }

    private func state(in path: String) -> State {
        guard let file = try? ReadOnlyFile(path: path), let identity = try? file.identity() else { return .notFound }
        if let entry = known[path], entry.identity == identity { return entry.state }
        let state = (try? file.readAll(limit: Self.fileLimit)).map(find) ?? .notFound
        known[path] = (identity, state)
        return state
    }

    private func find(in data: Data) -> State {
        guard let root = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let entries = (root["extensions"] as? [String: Any])?["settings"] as? [String: Any] else { return .notFound }
        let matches = entries.values.compactMap { $0 as? [String: Any] }.filter { entry in
            (entry["path"] as? String).map { $0.hasPrefix("/") && Self.comparable($0) == folder } ?? false
        }
        guard !matches.isEmpty else { return .notFound }
        return matches.contains { !Self.isOff($0) } ? .loaded : .turnedOff
    }

    /// `state` 0 in older versions; a list, or a number made of flags, of reasons in newer ones.
    private static func isOff(_ entry: [String: Any]) -> Bool {
        if let reasons = entry["disable_reasons"] as? [Any] { return !reasons.isEmpty }
        if let reasons = entry["disable_reasons"] as? Int { return reasons != 0 }
        return entry["state"] as? Int == 0
    }

    private static func comparable(_ path: String) -> String {
        URL(filePath: path, directoryHint: .isDirectory).resolvingSymlinksInPath().path(percentEncoded: false)
            .precomposedStringWithCanonicalMapping.lowercased().asAbsoluteDirectory ?? ""
    }
}
