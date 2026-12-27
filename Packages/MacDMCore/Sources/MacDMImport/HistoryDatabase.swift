import Foundation
import SQLite3

/// Why one profile's downloads could not be read. The other profiles are not affected.
public enum HistoryProblem: Error, Sendable, Equatable, CaseIterable {
    case missing, busy, damaged, unknownFormat, tooLarge, tooSlow, unreadable

    public var message: String {
        switch self {
        case .missing: "This profile has no download history."
        case .busy: "The browser is saving its history, or did not quit properly. Open the browser, quit it, then check again."
        case .damaged: "The download history is damaged and cannot be read."
        case .unknownFormat: "The download history is in a newer format that MacDM does not know."
        case .tooLarge: "The download history is too large to read."
        case .tooSlow: "The download history took too long to read."
        case .unreadable: "The download history could not be read."
        }
    }
}

/// A profile's `History`, read from a private copy. The browser's own files are only opened for
/// reading and never by SQLite, so no lock, journal, or checkpoint can reach them. The copy goes
/// away with this object.
final class HistoryDatabase {
    static let sizeLimit: Int64 = 2 << 30
    static let folderPrefix = "macdm-history-"
    private static let attempts = 3
    /// SQLite calls back after this many of its steps.
    private static let stepsPerCheck: Int32 = 20_000

    /// Ends a statement when the task is cancelled or the time is up.
    private final class Watch {
        let deadline: ContinuousClock.Instant
        init(limit: Duration) { deadline = .now + limit }
        var isOver: Bool { Task.isCancelled || .now > deadline }
    }

    private let copy: URL
    private var handle: OpaquePointer?
    private let watch: Watch

    /// `file` is the live `History`.
    init(_ file: URL, temporaryDirectory: URL, timeLimit: Duration = .seconds(60)) throws {
        copy = temporaryDirectory.appending(path: Self.folderPrefix + UUID().uuidString, directoryHint: .isDirectory)
        watch = Watch(limit: timeLimit)
        // Everything is initialised, so `deinit` also runs when one of these throws.
        try FileManager.default.createDirectory(at: copy, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let path = copy.appending(path: "History", directoryHint: .notDirectory).path(percentEncoded: false)
        try Self.copyConsistently(file.path(percentEncoded: false), to: path)
        try open(path)
    }

    deinit {
        sqlite3_close_v2(handle)
        try? FileManager.default.removeItem(at: copy)
    }

    /// Copies left behind by a crash.
    static func removeLeftovers(in directory: URL, olderThan age: TimeInterval = 3_600, now: Date) {
        let folders = (try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: [.contentModificationDateKey])) ?? []
        for folder in folders where folder.lastPathComponent.hasPrefix(folderPrefix) {
            guard UUID(uuidString: String(folder.lastPathComponent.dropFirst(folderPrefix.count))) != nil,
                  let changed = try? folder.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate,
                  now.timeIntervalSince(changed) > age else { continue }
            try? FileManager.default.removeItem(at: folder)
        }
    }

    // MARK: Copying

    /// The database and its journals must be from the same moment. When one changed meanwhile they
    /// are copied again.
    private static func copyConsistently(_ source: String, to target: String) throws {
        for _ in 0..<attempts {
            try Task.checkCancellation()
            let before = try identities(source)
            for suffix in suffixes {
                unlink(target + suffix)
                if before[suffix] != nil { try copyFile(source + suffix, to: target + suffix) }
            }
            if try identities(source) == before { return }
        }
        throw HistoryProblem.busy
    }

    private static let suffixes = ["", "-journal", "-wal"]

    private static func identities(_ path: String) throws -> [String: ReadOnlyFile.Identity] {
        var result: [String: ReadOnlyFile.Identity] = [:]
        var size: Int64 = 0
        for suffix in suffixes {
            guard let file = try openIfPresent(path + suffix) else {
                if suffix.isEmpty { throw HistoryProblem.missing }
                continue
            }
            guard let identity = try? file.identity() else { throw HistoryProblem.unreadable }
            result[suffix] = identity
            size += min(max(identity.size, 0), sizeLimit + 1)
        }
        guard size <= sizeLimit else { throw HistoryProblem.tooLarge }
        return result
    }

    private static func openIfPresent(_ path: String) throws -> ReadOnlyFile? {
        do { return try ReadOnlyFile(path: path) } catch {
            if (error as? ReadOnlyFile.Failure)?.code == ENOENT { return nil }
            throw HistoryProblem.unreadable
        }
    }

    private static func copyFile(_ source: String, to target: String) throws {
        // Gone since it was looked at: the comparison afterwards notices.
        guard let file = try openIfPresent(source) else { return }
        if fclonefileat(file.descriptor, AT_FDCWD, target, UInt32(CLONE_NOOWNERCOPY)) == 0 {
            // A clone takes over the original's permissions.
            chmod(target, 0o600)
            return
        }
        let descriptor = Darwin.open(target, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard descriptor >= 0 else { throw HistoryProblem.unreadable }
        defer { Darwin.close(descriptor) }
        var offset: Int64 = 0
        while true {
            try Task.checkCancellation()
            guard let bytes = try? file.readSome(at: offset, count: 4 << 20) else { throw HistoryProblem.unreadable }
            if bytes.isEmpty { return }
            var written = 0
            while written < bytes.count {
                let count = bytes[written...].withUnsafeBytes { write(descriptor, $0.baseAddress, $0.count) }
                if count < 0 {
                    if errno == EINTR { continue }
                    throw HistoryProblem.unreadable
                }
                written += count
            }
            offset += Int64(bytes.count)
            guard offset <= sizeLimit else { throw HistoryProblem.tooLarge }
        }
    }

    // MARK: SQLite

    private func open(_ path: String) throws {
        guard sqlite3_open_v2(path, &handle, SQLITE_OPEN_READONLY | SQLITE_OPEN_NOMUTEX | SQLITE_OPEN_PRIVATECACHE, nil) == SQLITE_OK
        else { throw problem() }
        sqlite3_extended_result_codes(handle, 1)
        // No text in a real history comes near this.
        sqlite3_limit(handle, SQLITE_LIMIT_LENGTH, 16 << 20)
        sqlite3_limit(handle, SQLITE_LIMIT_ATTACHED, 0)
        sqlite3_progress_handler(handle, Self.stepsPerCheck, { context in
            guard let context else { return 1 }
            return Unmanaged<Watch>.fromOpaque(context).takeUnretainedValue().isOver ? 1 : 0
        }, Unmanaged.passUnretained(watch).toOpaque())
        for pragma in ["PRAGMA trusted_schema=OFF", "PRAGMA query_only=ON", "PRAGMA temp_store=MEMORY"] {
            guard sqlite3_exec(handle, pragma, nil, nil, nil) == SQLITE_OK else { throw problem() }
        }
    }

    /// The names of an ordinary table's columns; empty when there is no such table. A view or a
    /// virtual table could run anything.
    func columns(of table: String) throws -> Set<String> {
        let kind = try prepare("SELECT 1 FROM sqlite_schema WHERE type = 'table' AND name = ?1 AND sql LIKE 'CREATE TABLE%'")
        kind.bind(table)
        guard try kind.step() else { return [] }
        let statement = try prepare("SELECT name FROM pragma_table_info(?1)")
        statement.bind(table)
        var names: Set<String> = []
        while names.count < 1_000, try statement.step() {
            if let name = statement.text(0, limit: 200) { names.insert(name) }
        }
        return names
    }

    func prepare(_ sql: String) throws -> Statement {
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(handle, sql, -1, &statement, nil) == SQLITE_OK, let statement else { throw problem() }
        return Statement(statement, owner: self)
    }

    /// What the last error means.
    private func problem() -> any Error {
        let code = handle == nil ? SQLITE_CANTOPEN : sqlite3_extended_errcode(handle)
        // READONLY_ROLLBACK and READONLY_RECOVERY: a half-finished change that only a writer may undo.
        if code == SQLITE_READONLY | 3 << 8 || code == SQLITE_READONLY | 1 << 8 { return HistoryProblem.busy }
        switch code & 0xFF {
        case SQLITE_INTERRUPT: return Task.isCancelled ? CancellationError() : HistoryProblem.tooSlow
        case SQLITE_BUSY, SQLITE_LOCKED, SQLITE_READONLY: return HistoryProblem.busy
        case SQLITE_CORRUPT, SQLITE_NOTADB, SQLITE_TOOBIG, SQLITE_FORMAT: return HistoryProblem.damaged
        // The statements are ours, so a statement that does not fit means another schema.
        case SQLITE_ERROR, SQLITE_SCHEMA: return HistoryProblem.unknownFormat
        default: return HistoryProblem.unreadable
        }
    }

    final class Statement {
        private let statement: OpaquePointer
        private let owner: HistoryDatabase

        fileprivate init(_ statement: OpaquePointer, owner: HistoryDatabase) {
            self.statement = statement
            self.owner = owner
        }

        deinit { sqlite3_finalize(statement) }

        /// False at the end.
        func step() throws -> Bool {
            switch sqlite3_step(statement) {
            case SQLITE_ROW: return true
            case SQLITE_DONE: return false
            default: throw owner.problem()
            }
        }

        func reset() { sqlite3_reset(statement) }
        func bind(_ value: Int64) { sqlite3_bind_int64(statement, 1, value) }
        func bind(_ text: String) {
            // SQLITE_TRANSIENT: SQLite makes its own copy.
            sqlite3_bind_text(statement, 1, text, -1, unsafeBitCast(-1, to: sqlite3_destructor_type.self))
        }

        /// nil for anything that is not a whole number.
        func integer(_ column: Int32) -> Int64? {
            sqlite3_column_type(statement, column) == SQLITE_INTEGER ? sqlite3_column_int64(statement, column) : nil
        }

        /// nil for anything that is not valid text of at most `limit` bytes without a NUL.
        func text(_ column: Int32, limit: Int) -> String? {
            guard sqlite3_column_type(statement, column) == SQLITE_TEXT, let bytes = sqlite3_column_text(statement, column) else { return nil }
            let count = Int(sqlite3_column_bytes(statement, column))
            guard count > 0, count <= limit else { return nil }
            let buffer = UnsafeBufferPointer(start: bytes, count: count)
            return buffer.contains(0) ? nil : String(validating: buffer, as: UTF8.self)
        }
    }
}
