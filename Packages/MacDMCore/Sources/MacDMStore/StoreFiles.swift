import Foundation
import MacDMModels
import os

/// File handling shared by the stores.
enum StoreFiles {
    static let log = Logger(subsystem: "local.macdm.app", category: "store")

    /// Creates the data directory, or narrows an existing one, to mode 0700 (spec/02 section 4).
    static func prepareDataDirectory(_ paths: AppPaths) throws {
        try prepare(paths.dataDirectory)
    }

    /// Creates `directory`, which must be the data directory or lie inside it.
    static func prepare(_ directory: URL, in paths: AppPaths) throws {
        try prepareDataDirectory(paths)
        try prepare(directory)
    }

    private static func prepare(_ directory: URL) throws {
        try FileManager.default.createDirectory(
            at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        guard chmod(directory.path(percentEncoded: false), 0o700) == 0 else { throw POSIXError.last() }
    }

    /// nil when the file does not exist. Anything else that stops it being read throws, so that an
    /// unreadable file is never mistaken for an absent one. Larger than `limit` counts as damaged.
    static func read(_ url: URL, limit: Int) throws -> Data? {
        // `open` rather than Foundation, which can report a directory in the way as a missing file.
        let descriptor = open(url.path(percentEncoded: false), O_RDONLY | O_CLOEXEC | O_NONBLOCK)
        guard descriptor >= 0 else {
            if errno == ENOENT { return nil }
            throw POSIXError.last()
        }
        let handle = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        var information = stat()
        guard fstat(descriptor, &information) == 0 else { throw POSIXError.last() }
        guard information.st_mode & S_IFMT == S_IFREG else { throw POSIXError(.EFTYPE) }
        guard information.st_size <= limit else { throw StoreError.tooLarge(url.lastPathComponent) }
        return try handle.readToEnd() ?? Data()
    }

    /// Moves a damaged file to `<stem>.corrupt-<timestamp><suffix>.json` beside itself.
    static func quarantine(_ url: URL, suffix: String = "", now: Date = .now) throws -> URL {
        let stamp = now.formatted(Date.ISO8601FormatStyle(dateSeparator: .omitted, timeSeparator: .omitted))
        let stem = url.lastPathComponent.prefix { $0 != "." }
        let directory = url.deletingLastPathComponent()
        var attempt = 1
        while true {
            let counter = attempt == 1 ? "" : "-\(attempt)"
            let destination = directory.appending(
                path: "\(stem).corrupt-\(stamp)\(suffix)\(counter).json", directoryHint: .notDirectory)
            // RENAME_EXCL: never replace an earlier damaged file.
            if renamex_np(url.path(percentEncoded: false), destination.path(percentEncoded: false), UInt32(RENAME_EXCL)) == 0 {
                return destination
            }
            guard errno == EEXIST, attempt < 1000 else { throw POSIXError.last() }
            attempt += 1
        }
    }

    /// Removes temporary files left beside `url` by a process that died while writing it.
    static func removeTemporaries(of url: URL) {
        let directory = url.deletingLastPathComponent()
        let prefix = url.lastPathComponent + ".tmp-"
        let names = (try? FileManager.default.contentsOfDirectory(atPath: directory.path(percentEncoded: false))) ?? []
        for name in names where name.hasPrefix(prefix) {
            try? FileManager.default.removeItem(at: directory.appending(path: name, directoryHint: .notDirectory))
        }
    }
}

enum StoreError: Error, Equatable {
    case tooLarge(String)
    case wrongJob
    case newerVersion(Int)
    case keychain(OSStatus)
    case codeSignature(OSStatus)
}
