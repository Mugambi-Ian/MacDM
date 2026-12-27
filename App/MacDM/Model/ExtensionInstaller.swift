import AppKit
import MacDMCapture
import MacDMModels

/// Supplies the pairing token the browser extension asks for. The capture server is the real one.
protocol PairingTokenProviding: Sendable {
    func token() async throws -> String
}

extension CaptureServer: PairingTokenProviding {}

/// A Chromium-family browser the unpacked extension can be loaded into.
enum ChromiumBrowser: String, CaseIterable, Identifiable, Sendable {
    case chrome, brave, edge, arc

    var id: String { rawValue }

    var name: String {
        switch self {
        case .chrome: "Google Chrome"
        case .brave: "Brave"
        case .edge: "Microsoft Edge"
        case .arc: "Arc"
        }
    }

    var bundleIdentifier: String {
        switch self {
        case .chrome: "com.google.Chrome"
        case .brave: "com.brave.Browser"
        case .edge: "com.microsoft.edgemac"
        case .arc: "company.thebrowser.Browser"
        }
    }

    /// Typed into the address bar: a web address of this kind cannot be opened from outside.
    var extensionsPage: String {
        switch self {
        case .chrome: "chrome://extensions"
        case .brave: "brave://extensions"
        case .edge: "edge://extensions"
        case .arc: "arc://extensions"
        }
    }

    /// Asks Launch Services which of these are installed. Nothing in a browser's folders is read.
    static func installed(
        lookup: (String) -> URL? = { NSWorkspace.shared.urlForApplication(withBundleIdentifier: $0) }
    ) -> [ChromiumBrowser] {
        allCases.filter { lookup($0.bundleIdentifier) != nil }
    }
}

/// Copies the bundled web extension to a folder that survives app rebuilds (spec/07 section 5.1).
/// MacDM writes only into its own data directory, never into a browser profile.
struct ExtensionInstaller: Sendable {
    static let safariExtensionIdentifier = "local.macdm.app.safari"

    /// `Contents/Resources/WebExtension` in the app.
    var source: URL
    var destination: URL

    enum Outcome: Equatable {
        case installed(String)
        case upToDate
    }

    enum Failure: Error, Equatable {
        /// The bundled folder is missing or its manifest has no usable version.
        case noBundledExtension
    }

    /// Nil when the app carries no extension, as in a bare test bundle.
    static func bundled(into paths: AppPaths, resources: URL? = Bundle.main.resourceURL) -> ExtensionInstaller? {
        guard let source = resources?.appending(path: "WebExtension", directoryHint: .isDirectory),
              version(of: source) != nil
        else { return nil }
        return ExtensionInstaller(source: source, destination: paths.webExtensionDirectory)
    }

    /// Copies when nothing usable is installed or the bundled version is newer.
    @discardableResult
    func installIfNewer() throws -> Outcome {
        guard let bundled = Self.version(of: source) else { throw Failure.noBundledExtension }
        if let present = Self.version(of: destination), !Self.isNewer(bundled, than: present) {
            return .upToDate
        }
        let files = FileManager.default
        let parent = destination.deletingLastPathComponent()
        try files.createDirectory(at: parent, withIntermediateDirectories: true)
        // Copied beside the destination first, so that a failed copy leaves the old folder whole.
        let staging = parent.appending(path: ".WebExtension-\(UUID().uuidString)", directoryHint: .isDirectory)
        defer { try? files.removeItem(at: staging) }
        try files.copyItem(at: source, to: staging)
        try? files.removeItem(at: staging.appending(path: "tests"))
        if files.fileExists(atPath: destination.path(percentEncoded: false)) {
            _ = try files.replaceItemAt(destination, withItemAt: staging)
        } else {
            try files.moveItem(at: staging, to: destination)
        }
        return .installed(bundled.map(String.init).joined(separator: "."))
    }

    /// The manifest's version: up to four dot-separated numbers. Nil when it cannot be read.
    static func version(of folder: URL) -> [Int]? {
        struct Manifest: Decodable { let version: String }
        let file = folder.appending(path: "manifest.json", directoryHint: .notDirectory)
        guard let handle = try? FileHandle(forReadingFrom: file) else { return nil }
        defer { try? handle.close() }
        let limit = 64 * 1024
        guard let data = try? handle.read(upToCount: limit + 1), data.count <= limit,
              let manifest = try? JSONDecoder().decode(Manifest.self, from: data)
        else { return nil }
        return parse(manifest.version)
    }

    static func parse(_ text: String) -> [Int]? {
        let parts = text.split(separator: ".", omittingEmptySubsequences: false)
        guard (1...4).contains(parts.count) else { return nil }
        let numbers = parts.compactMap { part -> Int? in
            guard !part.isEmpty, part.count <= 9, part.allSatisfy({ $0.isASCII && $0.isNumber }) else { return nil }
            return Int(part)
        }
        return numbers.count == parts.count ? numbers : nil
    }

    /// Numeric, part by part; a missing part counts as zero.
    static func isNewer(_ candidate: [Int], than present: [Int]) -> Bool {
        let count = max(candidate.count, present.count)
        func padded(_ version: [Int]) -> [Int] { version + Array(repeating: 0, count: count - version.count) }
        return padded(present).lexicographicallyPrecedes(padded(candidate))
    }
}
