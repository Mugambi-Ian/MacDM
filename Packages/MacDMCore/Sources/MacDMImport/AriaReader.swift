import Foundation
import MacDMModels

/// The session file of aria2, which Motrix uses too (spec/15 section 3.5).
struct AriaReader: AppReading {
    static let sessionLimit = 64 * 1024 * 1024
    private static let settingsLimit = 1024 * 1024
    /// As many files as a torrent can have.
    private static let fileLimit = 100_000
    /// aria2's own record of a download that is not complete. It is never opened.
    static let controlSuffix = ".aria2"
    /// aria2 can make a file in its whole size before that record is there, and writes the record at most
    /// this long afterwards (`auto-save-interval`, which goes up to 600 seconds).
    static let recordInterval: TimeInterval = 600

    let app: OtherApp
    let home: URL

    private var homePath: String { AppFiles.path(home) }

    /// aria2 has no usual place for its session: `aria2.conf` names it. Of those settings, which can
    /// hold passwords, only three are looked at.
    private struct Settings {
        var session: String?
        var directory: String?
    }

    private var settingsFile: URL? {
        [".aria2/aria2.conf", ".config/aria2/aria2.conf"].map { home.appending(path: $0, directoryHint: .notDirectory) }
            .first { (try? ReadOnlyFile(path: AppFiles.path($0), followSymbolicLink: true)) != nil }
    }

    private func settings() throws -> Settings {
        guard app == .aria2 else {
            let file = home.appending(path: OtherApp.motrix.folder, directoryHint: .isDirectory).appending(path: "download.session", directoryHint: .notDirectory)
            return Settings(session: AppFiles.path(file))
        }
        guard let settingsFile, let data = try? AppFiles.read(settingsFile, limit: Self.settingsLimit, followSymbolicLink: true)
        else { throw OtherAppProblem.unreadable }
        var found: [String: String] = [:]
        for line in String(decoding: data, as: UTF8.self).split(whereSeparator: \.isNewline) where !line.hasPrefix("#") {
            guard let (name, value) = Self.option(line), ["save-session", "input-file", "dir"].contains(name) else { continue }
            found[name] = value
        }
        return Settings(session: (found["save-session"] ?? found["input-file"]).flatMap(place), directory: found["dir"].flatMap(place))
    }

    func isPresent() -> Bool {
        guard app == .motrix else { return settingsFile != nil }
        return (try? settings().session.flatMap { try ReadOnlyFile(path: $0).identity().size }) ?? 0 > 0
    }

    func forEach(_ body: (AppEntry) throws -> Void) throws {
        let settings = try settings()
        guard let session = settings.session else { throw OtherAppProblem.noSession }
        let data: Data
        do {
            data = try ReadOnlyFile(path: session, followSymbolicLink: app == .aria2).readAll(limit: Self.sessionLimit)
        } catch let error as ReadOnlyFile.Failure where error.code == ENOENT {
            // Nothing was going on when it was last closed.
            return
        } catch {
            throw OtherAppProblem.unreadable
        }
        guard !data.starts(with: [0x1F, 0x8B]) else { throw OtherAppProblem.compressed }

        var links: [String] = []
        var options: [String: String] = [:]
        /// `index-out`, the one option that matters each time it is there.
        var renames: [String] = []
        func finish() throws {
            guard !links.isEmpty else { return }
            try body(entry(links, options, renames, settings))
            (links, options, renames) = ([], [:], [])
        }
        var start = data.startIndex
        while start < data.endIndex {
            let end = data[start...].firstIndex(of: 0x0A) ?? data.endIndex
            let line = String(decoding: data[start..<end], as: UTF8.self)
            start = end == data.endIndex ? end : end + 1
            if line.hasPrefix("#") || line.allSatisfy(\.isWhitespace) { continue }
            if line.hasPrefix(" ") || line.hasPrefix("\t") {
                guard !links.isEmpty, let (name, value) = Self.option(line[...]) else { continue }
                if name != "index-out" { options[name] = value } else if renames.count < Self.fileLimit { renames.append(value) }
            } else {
                try Task.checkCancellation()
                try finish()
                links = line.split(separator: "\t", maxSplits: 100).prefix(100).map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
            }
        }
        try finish()
    }

    private static func option(_ line: Substring) -> (name: String, value: String)? {
        guard let split = line.firstIndex(of: "=") else { return nil }
        return (line[..<split].trimmingCharacters(in: .whitespaces), line[line.index(after: split)...].trimmingCharacters(in: .whitespacesAndNewlines))
    }

    /// A path of the settings or the session. aria2 knows `${HOME}`; `~` comes from people.
    private func place(_ text: String) -> String? {
        var text = text.replacingOccurrences(of: "${HOME}", with: homePath)
        if text == "~" || text.hasPrefix("~/") { text = homePath + "/" + text.dropFirst(2) }
        return AppFiles.directory(text)
    }

    private func entry(_ links: [String], _ options: [String: String], _ renames: [String], _ settings: Settings) -> AppEntry {
        let directory = options["dir"].map(place) ?? settings.directory
        let first = links[0]
        if first.lowercased().hasPrefix("magnet:") {
            return .torrent(TorrentEntry(source: .magnet(first), directory: directory))
        }
        if let file = place(first) { return .torrent(torrent(file, directory, options, renames)) }

        let web = links.compactMap { URL(string: $0) }.filter(\.isWebURL).map { $0.separatingUserInfo().url }
        guard !web.isEmpty else {
            // A path without a folder: nobody knows where it is.
            return .leftOut(first.contains("://") ? .unsupportedLink : first.lowercased().hasSuffix(".torrent") ? .noTorrent : .unusable)
        }
        var link = LinkEntry(links: web, directory: directory, name: options["out"].flatMap { $0.isEmpty ? nil : $0 }, isPaused: options["pause"] == "true")
        if let referrer = options["referer"] {
            link.referrer = referrer == "*" ? web[0] : URL(string: referrer).flatMap { $0.isWebURL ? $0.separatingUserInfo().url : nil }
        }
        link.userAgent = options["user-agent"].flatMap { !$0.isEmpty && $0.isSafeHeaderValue && $0.utf8.count <= 1_024 ? $0 : nil }
        if let checksum = options["checksum"]?.lowercased(), checksum.hasPrefix("sha-256=") {
            let hash = String(checksum.dropFirst("sha-256=".count))
            if hash.utf8.count == 64, hash.allSatisfy({ $0.isASCII && $0.isHexDigit }) { link.sha256 = hash }
        }
        return .link(link)
    }

    private func torrent(_ file: String, _ directory: String?, _ options: [String: String], _ renames: [String]) -> TorrentEntry {
        var entry = TorrentEntry(source: .file(file), directory: directory)
        entry.controlSuffix = Self.controlSuffix
        /// Numbers from 1.
        for line in renames {
            guard let split = line.firstIndex(of: "="), let number = Int(line[..<split]), (1...Self.fileLimit).contains(number) else { continue }
            if entry.paths.count < number { entry.paths += Array(repeating: "", count: number - entry.paths.count) }
            entry.paths[number - 1] = String(line[line.index(after: split)...])
        }
        if let text = options["select-file"], !text.isEmpty {
            // Where ranges begin and end, so that many long ones take no longer than short ones.
            var changes = [Int](repeating: 0, count: Self.fileLimit + 1)
            var count = 0
            for part in text.split(separator: ",") {
                let ends = part.split(separator: "-", omittingEmptySubsequences: false).map { Int($0) }
                guard let first = ends.first ?? nil, let last = ends.last ?? nil, ends.count <= 2, first >= 1, first <= last, last <= Self.fileLimit else { continue }
                count = max(count, last)
                changes[first - 1] += 1
                changes[last] -= 1
            }
            var depth = 0
            let wanted = changes.prefix(count).map { change in
                depth += change
                return depth > 0
            }
            // Those beyond the last one that is named are not wanted either.
            if !wanted.isEmpty { (entry.unwanted, entry.isRestUnwanted) = (wanted.map { !$0 }, true) }
        }
        return entry
    }
}
