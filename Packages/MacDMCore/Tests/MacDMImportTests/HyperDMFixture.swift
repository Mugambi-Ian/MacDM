import CryptoKit
import Foundation
import MacDMImport
import MacDMModels
import MacDMTestSupport

/// Writes a synthetic HyperDM data folder and partial downloads (spec/03 section 8). Encodes from
/// the format description, not with the parser's code.
struct HyperDMFixture {
    static let mebibyte: Int64 = 1 << 20
    static let lastModified = "Thu, 01 Jan 2026 00:00:00 GMT"

    /// One job, and its partial files when `segments` is not nil.
    struct Download {
        var id = UUID()
        var name = "file.bin"
        var url: String
        var size: Int64
        var seed = 1
        var segments: [Segment]?
        /// Where real data ends in each segment. nil: at the cursor.
        var dataEnd: (@Sendable (Segment) -> Int64)?
        var etag: String? = "\"fixture\""
        var lastModified: String? = HyperDMFixture.lastModified
        /// The `<hash8>` file-name part; nil: the right one.
        var infix: String?
        var metaDest: String?
        var metaTotal: Int64?
        var metaURL: String?
        /// Added to, or replacing, the usual job fields.
        var fields: [String: JSONValue] = [:]
    }

    let temporary: TemporaryDirectory
    var destination: URL
    var paths: AppPaths { temporary.paths }

    init(destination: URL? = nil) throws {
        temporary = try TemporaryDirectory()
        self.destination = destination ?? temporary.paths.defaultDownloadDirectory
        for directory in [temporary.paths.hyperDMDirectory, self.destination] {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        }
    }

    var destinationPath: String { Self.path(destination) }

    static func path(_ url: URL) -> String {
        let path = url.path(percentEncoded: false)
        return path.count > 1 && path.hasSuffix("/") ? String(path.dropLast()) : path
    }

    // MARK: .meta

    static func meta(url: String, total: Int64?, etag: String?, lastModified: String?, dest: String, segments: [Segment]) -> Data {
        var data = Data()
        func integer(_ value: UInt64) { withUnsafeBytes(of: value.littleEndian) { data.append(contentsOf: $0) } }
        func string(_ text: String) {
            integer(UInt64(text.utf8.count))
            data.append(contentsOf: text.utf8)
        }
        func option<T>(_ value: T?, _ write: (T) -> Void) {
            data.append(value == nil ? 0 : 1)
            value.map(write)
        }
        string(url)
        option(total) { integer(UInt64(bitPattern: $0)) }
        option(etag, string)
        option(lastModified, string)
        string(dest)
        integer(UInt64(segments.count))
        for segment in segments {
            for value in [segment.start, segment.end, segment.cursor] { integer(UInt64(bitPattern: value)) }
        }
        return data
    }

    /// Equal segments aligned to 64 KiB, each with the given progress.
    static func segments(total: Int64, count: Int, progress: Int64) -> [Segment] {
        let length = (total / Int64(count)) & ~65535
        return (0..<Int64(count)).map { index in
            let start = index * length
            let end = index == Int64(count) - 1 ? total : start + length
            return Segment(start: start, end: end, cursor: min(end, start + progress))
        }
    }

    // MARK: Files

    func base(_ download: Download) -> String {
        "\(destinationPath)/\(download.name).\(download.infix ?? HyperDMMeta.hash8(url: download.url))"
    }

    func writePartial(_ download: Download) throws {
        guard let segments = download.segments else { return }
        let part = URL(filePath: base(download) + ".part"), meta = URL(filePath: base(download) + ".meta")
        try Data().write(to: part)
        let handle = try FileHandle(forWritingTo: part)
        try handle.truncate(atOffset: UInt64(download.size))
        let content = RangeContent(seed: download.seed, size: download.size)
        for segment in segments {
            var position = segment.start
            let end = download.dataEnd?(segment) ?? segment.cursor
            while position < end {
                let next = min(end, position + Self.mebibyte)
                try handle.seek(toOffset: UInt64(position))
                try handle.write(contentsOf: content.data(position..<next))
                position = next
            }
        }
        try handle.close()
        try Self.meta(url: download.metaURL ?? download.url, total: download.metaTotal ?? download.size, etag: download.etag,
                      lastModified: download.lastModified, dest: download.metaDest ?? "\(destinationPath)/\(download.name)",
                      segments: segments).write(to: meta)
        for file in [part, meta] { try Self.age(file) }
    }

    /// Sets the modification date to an hour ago.
    static func age(_ file: URL, seconds: TimeInterval = 3600) throws {
        try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSinceNow: -seconds)], ofItemAtPath: path(file))
    }

    func jobFields(_ download: Download) -> [String: JSONValue] {
        let usual: [String: JSONValue] = [
            "id": .string(download.id.uuidString.lowercased()), "name": .string(download.name), "url": .string(download.url),
            "dest": .string(destinationPath), "size": .int(download.size), "status": .object(["kind": .string("paused")]),
            "category": .string("archive"), "priority": .int(0), "error": .string(""), "created_at": .int(1_780_000_000),
            "connections": .int(8), "referer": .null, "user_agent": .null, "cookie": .null, "authorization": .null,
            "headers": .array([]), "expected_sha256": .null, "explicit_name": .bool(false), "auto_category": .bool(true),
            "follows_default": .bool(true), "paused_by_schedule": .bool(false), "auto_organized": .bool(false),
        ]
        return usual.merging(download.fields) { _, new in new }
    }

    var usualSettings: [String: JSONValue] {
        [
            "download_dir": .string(destinationPath), "default_connections": .int(12), "max_running_jobs": .int(5),
            "global_limit_bps": .int(0), "job_limit_bps": .int(0), "duplicate": .string("number"), "after_done": .string("none"),
            "theme": .string("system"), "density": .string("compact"), "locale": .string("en"), "clipboard_watch": .bool(false),
            "connect_timeout_secs": .int(1), "read_idle_timeout_secs": .int(45),
            "user_agent": .string("HyperDownloadManager/0.1"), "proxy": .string(""), "proxy_bypass": .string(""),
            "organize_subfolders": .bool(true), "auto_extract": .bool(true), "post_download_command": .string(""),
            "webhook_url": .string(""), "show_complete_dialog": .bool(true), "windows_local_time": .bool(true),
            "schedule_windows": .array([]), "bandwidth_windows": .array([]), "speed_profiles": .array([]), "rss_feeds": .array([]),
            "cloud_storages": .array([]), "p2p_enabled": .bool(false), "p2p_port": .int(17877), "p2p_peers": .array([]),
            "p2p_pairing_token": .string(""), "license": .null, "license_device_id": .null, "license_device_secret": .null,
            "license_device_machine": .null, "telemetry": .bool(false), "usage_stats": .bool(true), "crash_reports": .bool(true),
        ]
    }

    var stateFile: URL { paths.hyperDMDirectory.appending(path: "state.json") }

    func writeState(_ downloads: [Download], settings: [String: JSONValue] = [:], extra: [String: JSONValue] = [:]) throws {
        let root: [String: JSONValue] = [
            "jobs": .array(downloads.map { .object(jobFields($0)) }),
            "settings": .object(usualSettings.merging(settings) { _, new in new }),
            "uploads": .array([]), "extensions": .object(["allowed": .array([]), "blocked": .array([])]),
            "usage": .object(["starts": .int(3)]), "sales": .object(["shown": .int(1)]),
        ]
        try MacDMJSON.encoder().encode(JSONValue.object(root.merging(extra) { _, new in new })).write(to: stateFile)
        try Self.age(stateFile)
    }

    func write(_ downloads: [Download], settings: [String: JSONValue] = [:], extra: [String: JSONValue] = [:]) throws {
        for download in downloads { try writePartial(download) }
        try writeState(downloads, settings: settings, extra: extra)
    }

    // MARK: Proof that nothing was touched

    struct Fingerprint: Equatable {
        var hash: String
        var size: Int64
        var modified: [Int]
        var inode: UInt64
        var mode: UInt16
    }

    /// Every file in HyperDM's folder and every `.part` and `.meta` in the destination.
    func fingerprints() throws -> [String: Fingerprint] {
        var result: [String: Fingerprint] = [:]
        for directory in [paths.hyperDMDirectory, destination] {
            for name in try FileManager.default.contentsOfDirectory(atPath: Self.path(directory)) {
                guard directory != destination || name.hasSuffix(".part") || name.hasSuffix(".meta") else { continue }
                let file = Self.path(directory) + "/" + name
                var info = stat()
                guard lstat(file, &info) == 0 else { throw CocoaError(.fileReadUnknown) }
                result[file] = Fingerprint(hash: try Self.sha256(file), size: info.st_size,
                                           modified: [info.st_mtimespec.tv_sec, info.st_mtimespec.tv_nsec],
                                           inode: info.st_ino, mode: info.st_mode)
            }
        }
        return result
    }

    static func sha256(_ path: String) throws -> String {
        let handle = try FileHandle(forReadingFrom: URL(filePath: path))
        defer { try? handle.close() }
        var hasher = SHA256()
        while let data = try handle.read(upToCount: 4 << 20), !data.isEmpty { hasher.update(data: data) }
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }
}
