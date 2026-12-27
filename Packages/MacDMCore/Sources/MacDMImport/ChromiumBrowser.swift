import Foundation

/// The browsers that keep their data the way Chrome does.
public enum ChromiumBrowser: String, CaseIterable, Identifiable, Sendable, Codable {
    case chrome, chromium, brave, edge, arc, vivaldi

    public var id: String { rawValue }

    public var name: String {
        switch self {
        case .chrome: "Google Chrome"
        case .chromium: "Chromium"
        case .brave: "Brave"
        case .edge: "Microsoft Edge"
        case .arc: "Arc"
        case .vivaldi: "Vivaldi"
        }
    }

    public var bundleIdentifier: String {
        switch self {
        case .chrome: "com.google.Chrome"
        case .chromium: "org.chromium.Chromium"
        case .brave: "com.brave.Browser"
        case .edge: "com.microsoft.edgemac"
        case .arc: "company.thebrowser.Browser"
        case .vivaldi: "com.vivaldi.Vivaldi"
        }
    }

    /// Typed into the address bar.
    public var extensionsPage: String {
        switch self {
        case .chrome, .chromium: "chrome://extensions"
        case .brave: "brave://extensions"
        case .edge: "edge://extensions"
        case .arc: "arc://extensions"
        case .vivaldi: "vivaldi://extensions"
        }
    }

    /// What MacDM's extension calls the browser it runs in: some cannot be told from Chrome.
    public var reportedName: String {
        switch self {
        case .chrome, .chromium, .arc, .vivaldi: "Chrome"
        case .brave: "Brave"
        case .edge: "Edge"
        }
    }

    /// Below `~/Library/Application Support`.
    var dataPath: String {
        switch self {
        case .chrome: "Google/Chrome"
        case .chromium: "Chromium"
        case .brave: "BraveSoftware/Brave-Browser"
        case .edge: "Microsoft Edge"
        case .arc: "Arc/User Data"
        case .vivaldi: "Vivaldi"
        }
    }

    public func dataDirectory(in support: URL) -> URL { support.appending(path: dataPath, directoryHint: .isDirectory) }
}

public struct BrowserProfile: Sendable, Hashable, Identifiable {
    public var browser: ChromiumBrowser
    /// The folder's name, for example `Profile 1`.
    public var directoryName: String
    /// The name the owner gave it, or the folder's.
    public var name: String
    public var id: String { "\(browser.rawValue)/\(directoryName)" }

    public init(browser: ChromiumBrowser, directoryName: String, name: String) {
        self.browser = browser
        self.directoryName = directoryName
        self.name = name
    }
}

/// A browser that has a data folder on this Mac.
public struct FoundBrowser: Sendable, Equatable, Identifiable {
    public var browser: ChromiumBrowser
    public var profiles: [BrowserProfile]
    public var id: String { browser.id }

    public init(browser: ChromiumBrowser, profiles: [BrowserProfile]) {
        self.browser = browser
        self.profiles = profiles
    }
}

/// Looks for browsers and their profiles. Of `Local State` only the profile names are used.
public struct BrowserFinder: Sendable {
    static let stateLimit = 32 << 20
    static let profileLimit = 100
    static let nameLimit = 100

    /// `~/Library/Application Support`, or a folder that stands in for it.
    public var supportDirectory: URL

    public init(supportDirectory: URL) { self.supportDirectory = supportDirectory }

    public func browsers() -> [FoundBrowser] {
        ChromiumBrowser.allCases.compactMap { browser in
            let root = browser.dataDirectory(in: supportDirectory).path(percentEncoded: false)
            guard Self.isDirectory(root) else { return nil }
            return FoundBrowser(browser: browser, profiles: profiles(of: browser))
        }
    }

    func directory(of profile: BrowserProfile) -> URL {
        profile.browser.dataDirectory(in: supportDirectory).appending(path: profile.directoryName, directoryHint: .isDirectory)
    }

    private func profiles(of browser: ChromiumBrowser) -> [BrowserProfile] {
        let root = browser.dataDirectory(in: supportDirectory)
        var names = Self.names(in: root.appending(path: "Local State", directoryHint: .notDirectory))
        // Profiles that `Local State` does not list, or all of them when it cannot be read.
        for name in (try? FileManager.default.contentsOfDirectory(atPath: root.path(percentEncoded: false))) ?? []
        where names[name] == nil && (name == "Default" || name.wholeMatch(of: /Profile \d{1,6}/) != nil) {
            names[name] = ""
        }
        return names.keys
            .filter { $0.isPlainFileName && Self.isDirectory(root.appending(path: $0).path(percentEncoded: false)) }
            .sorted { $0.localizedStandardCompare($1) == .orderedAscending }
            .prefix(Self.profileLimit)
            .map { BrowserProfile(browser: browser, directoryName: $0, name: names[$0].flatMap { $0.isEmpty ? nil : $0 } ?? Self.shown($0)) }
    }

    private static func names(in file: URL) -> [String: String] {
        guard let data = try? ReadOnlyFile(path: file.path(percentEncoded: false)).readAll(limit: stateLimit),
              let root = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let cache = (root["profile"] as? [String: Any])?["info_cache"] as? [String: Any] else { return [:] }
        return cache.mapValues { shown(($0 as? [String: Any])?["name"] as? String ?? "") }
    }

    /// One short line without control or direction characters.
    private static func shown(_ name: String) -> String {
        let scalars = name.unicodeScalars.filter { !$0.properties.isBidiControl && $0.properties.generalCategory != .control }
        return String(String(String.UnicodeScalarView(scalars)).trimmingCharacters(in: .whitespacesAndNewlines).prefix(nameLimit))
    }

    static func isDirectory(_ path: String) -> Bool {
        var info = stat()
        return !path.utf8.contains(0) && lstat(path, &info) == 0 && info.st_mode & S_IFMT == S_IFDIR
    }
}
