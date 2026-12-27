import Foundation
import MacDMModels
import UniformTypeIdentifiers

extension UTType {
    /// A row being dragged within the table. Declared in Info.plist.
    static let macdmJob = UTType(exportedAs: "local.macdm.job-id")
}

/// Turns drops, pastes, and opened files into web links. Everything read here is untrusted.
enum LinkInput {
    static let maximumFileBytes = 1_000_000
    static let maximumLinks = 1_000

    static let dropTypes: [UTType] = [.url, .fileURL, .plainText]

    static func urls(inFile file: URL) -> [URL] {
        guard file.isFileURL, ["webloc", "url", "txt"].contains(file.pathExtension.lowercased()),
              (try? file.resourceValues(forKeys: [.isRegularFileKey]))?.isRegularFile == true,
              let handle = try? FileHandle(forReadingFrom: file) else { return [] }
        defer { try? handle.close() }
        guard let data = try? handle.read(upToCount: maximumFileBytes) else { return [] }
        return urls(inData: data, pathExtension: file.pathExtension.lowercased())
    }

    static func urls(inData data: Data, pathExtension: String) -> [URL] {
        if pathExtension == "webloc" {
            let plist = (try? PropertyListSerialization.propertyList(from: data, format: nil)) as? [String: Any]
            guard let text = plist?["URL"] as? String, let url = URL(string: text), url.isWebURL else { return [] }
            return [url]
        }
        let text = String(decoding: data, as: UTF8.self)
        if pathExtension == "url" {
            for line in text.split(whereSeparator: \.isNewline) where line.uppercased().hasPrefix("URL=") {
                if let url = URL(string: line.dropFirst(4).trimmingCharacters(in: .whitespaces)), url.isWebURL { return [url] }
            }
            return []
        }
        return Array(URLExtraction.urls(in: text).prefix(maximumLinks))
    }

    /// Web links pass through; link files are read.
    static func urls(opened: [URL]) -> [URL] {
        unique(opened.flatMap { $0.isFileURL ? urls(inFile: $0) : $0.isWebURL ? [$0] : [] })
    }

    static func unique(_ urls: [URL]) -> [URL] {
        var seen = Set<URL>()
        return Array(urls.filter { seen.insert($0).inserted }.prefix(maximumLinks))
    }

    @MainActor
    static func urls(from providers: [NSItemProvider]) async -> [URL] {
        var found: [URL] = []
        for provider in providers {
            if provider.hasItemConformingToTypeIdentifier(UTType.fileURL.identifier) {
                if let url = await url(from: provider) { found += urls(inFile: url) }
            } else if provider.hasItemConformingToTypeIdentifier(UTType.url.identifier) {
                if let url = await url(from: provider), url.isWebURL { found.append(url) }
            } else if let text = await string(from: provider) {
                found += URLExtraction.urls(in: String(text.prefix(maximumFileBytes)))
            }
        }
        return unique(found)
    }

    @MainActor
    private static func url(from provider: NSItemProvider) async -> URL? {
        await withCheckedContinuation { continuation in
            _ = provider.loadObject(ofClass: URL.self) { url, _ in continuation.resume(returning: url) }
        }
    }

    @MainActor
    private static func string(from provider: NSItemProvider) async -> String? {
        await withCheckedContinuation { continuation in
            _ = provider.loadObject(ofClass: String.self) { text, _ in continuation.resume(returning: text) }
        }
    }
}
