import MacDMModels

/// Which files are worth taking over. Shared by everything that applies the capture settings.
public enum CaptureRules {
    /// True when `host` is one of `sites` or a subdomain of one, as the browser extension decides
    /// it. An entry may be written `example.com`, `*.example.com` or `Example.com.`.
    public static func isListed(host: String, in sites: [String]) -> Bool {
        let host = host.lowercased()
        guard !host.isEmpty else { return false }
        return sites.contains { entry in
            var listed = entry.trimmingCharacters(in: .whitespaces).lowercased()
            if listed.hasPrefix("*.") { listed.removeFirst(2) }
            while listed.hasSuffix(".") { listed.removeLast() }
            return !listed.isEmpty && (host == listed || host.hasSuffix("." + listed))
        }
    }

    /// True when the file's extension is in `extensions` (`Settings.captureExtensions`), or when the
    /// name is a numbered archive volume (`x.r00`, `x.7z.001`, `x.z01`) and the archive's own type
    /// is. A bare `x.001` has no type of its own, so only listing `001` captures it.
    public static func matches(fileName: String, extensions: [String]) -> Bool {
        let name = fileName.lowercased()
        func isListed(_ type: String) -> Bool { extensions.contains { normalised($0) == type } }

        let hasListedExtension = extensions.contains { entry in
            let suffix = "." + normalised(entry)
            return suffix.count > 1 && name.count > suffix.count && name.hasSuffix(suffix)
        }
        if hasListedExtension { return true }
        return switch ArchiveSet.identify(fileName: name)?.style {
        case .partNRar, .rNN: isListed("rar")
        case .sevenZipNNN: isListed("7z")
        case .zipNNN, .zNN: isListed("zip")
        case .genericSplit, nil: false
        }
    }

    /// The settings hold them lowercase without a dot, but the owner may have typed `.ZIP`.
    private static func normalised(_ entry: String) -> String {
        let text = entry.lowercased()
        return text.hasPrefix(".") ? String(text.dropFirst()) : text
    }
}
