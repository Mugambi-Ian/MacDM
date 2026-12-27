import CryptoKit
import Foundation
import MacDMImport
import MacDMModels
import MacDMTestSupport
import SQLite3

/// Writes made-up browser folders: `Local State`, profiles, and `History` databases with the two
/// download tables as Chrome makes them.
struct BrowserFixture {
    struct Row {
        enum State: Int64 { case inProgress = 0, complete, cancelled, bug, interrupted }

        var state = State.complete
        var danger: Int64 = 0
        /// The chain, the first address first.
        var links = ["https://files.example.com/a.zip"]
        /// Only a name: in the fixture's downloads folder.
        var target: String? = "a.zip"
        var current: String?
        var received: Int64 = 1_000
        var total: Int64 = 1_000
        var started = Date(timeIntervalSince1970: 1_760_000_000)
        var ended: Date? = Date(timeIntervalSince1970: 1_760_000_060)
        var referrer = ""
        var tabURL = ""
        var etag = ""
        var lastModified = ""
        var method = "GET"
    }

    static let tables = """
        CREATE TABLE downloads (id INTEGER PRIMARY KEY,guid VARCHAR NOT NULL,current_path LONGVARCHAR NOT NULL,target_path LONGVARCHAR NOT NULL,start_time INTEGER NOT NULL,received_bytes INTEGER NOT NULL,total_bytes INTEGER NOT NULL,state INTEGER NOT NULL,danger_type INTEGER NOT NULL,interrupt_reason INTEGER NOT NULL,hash BLOB NOT NULL,end_time INTEGER NOT NULL,opened INTEGER NOT NULL,last_access_time INTEGER NOT NULL,transient INTEGER NOT NULL,referrer VARCHAR NOT NULL,site_url VARCHAR NOT NULL,embedder_download_data VARCHAR NOT NULL,tab_url VARCHAR NOT NULL,tab_referrer_url VARCHAR NOT NULL,http_method VARCHAR NOT NULL,by_ext_id VARCHAR NOT NULL,by_ext_name VARCHAR NOT NULL,by_web_app_id VARCHAR NOT NULL,etag VARCHAR NOT NULL,last_modified VARCHAR NOT NULL,mime_type VARCHAR(255) NOT NULL,original_mime_type VARCHAR(255) NOT NULL);
        CREATE TABLE downloads_url_chains (id INTEGER NOT NULL,chain_index INTEGER NOT NULL,url LONGVARCHAR NOT NULL, PRIMARY KEY (id, chain_index));
        """

    let temporary: TemporaryDirectory
    var support: URL { temporary.url.appending(path: "support", directoryHint: .isDirectory) }
    var scratch: URL { temporary.url.appending(path: "scratch", directoryHint: .isDirectory) }
    var paths: AppPaths { temporary.paths }
    var downloads: String { Self.path(paths.defaultDownloadDirectory) }

    init() throws {
        temporary = try TemporaryDirectory()
        for folder in [support, scratch, paths.defaultDownloadDirectory, paths.dataDirectory] {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        }
    }

    static func path(_ url: URL) -> String {
        let path = url.path(percentEncoded: false)
        return path.count > 1 && path.hasSuffix("/") ? String(path.dropLast()) : path
    }

    // MARK: Browsers

    func root(_ browser: ChromiumBrowser) -> URL { browser.dataDirectory(in: support) }
    func profile(_ browser: ChromiumBrowser, _ directory: String = "Default") -> URL {
        root(browser).appending(path: directory, directoryHint: .isDirectory)
    }
    func history(_ browser: ChromiumBrowser, _ directory: String = "Default") -> URL {
        profile(browser, directory).appending(path: "History", directoryHint: .notDirectory)
    }

    /// `names`: folder to shown name, as in `Local State`.
    func addBrowser(_ browser: ChromiumBrowser, profiles names: [String: String]) throws {
        for directory in names.keys { try FileManager.default.createDirectory(at: profile(browser, directory), withIntermediateDirectories: true) }
        try FileManager.default.createDirectory(at: root(browser), withIntermediateDirectories: true)
        let state = ["profile": ["info_cache": names.mapValues { ["name": $0, "user_name": "someone@example.com"] }]]
        try JSONSerialization.data(withJSONObject: state).write(to: root(browser).appending(path: "Local State"))
    }

    /// One browser with one profile and this history.
    func addChrome(_ rows: [Row]) throws {
        try addBrowser(.chrome, profiles: ["Default": "Personal"])
        try write(rows, to: history(.chrome))
    }

    // MARK: History

    static func stamp(_ date: Date?) -> Int64 { date.map { Int64(($0.timeIntervalSince1970 + 11_644_473_600) * 1_000_000) } ?? 0 }

    func write(_ rows: [Row], to file: URL, setup: String = "") throws {
        let database = try Database(file)
        try database.run(setup + Self.tables + "BEGIN;")
        try insert(rows, into: database)
        try database.run("COMMIT;")
    }

    func insert(_ rows: [Row], into database: Database, firstID: Int64 = 1) throws {
        for (index, row) in rows.enumerated() {
            let id = firstID + Int64(index)
            func place(_ name: String?) -> String { name.map { $0.isEmpty || $0.hasPrefix("/") ? $0 : downloads + "/" + $0 } ?? "" }
            try database.run("""
                INSERT INTO downloads VALUES (?1,'guid',?2,?3,?4,?5,?6,?7,?8,0,x'',?9,0,0,0,?10,'','',?11,'',?14,'','','',?12,?13,'','')
                """, [.int(id), .text(place(row.current ?? row.target)), .text(place(row.target)), .int(Self.stamp(row.started)), .int(row.received),
                      .int(row.total), .int(row.state.rawValue), .int(row.danger), .int(Self.stamp(row.ended)), .text(row.referrer),
                      .text(row.tabURL), .text(row.etag), .text(row.lastModified), .text(row.method)])
            for (position, link) in row.links.enumerated() {
                try database.run("INSERT INTO downloads_url_chains VALUES (?1,?2,?3)", [.int(id), .int(Int64(position)), .text(link)])
            }
        }
    }

    @discardableResult
    func writeFile(_ name: String, _ data: Data = Data(count: 1_000), age: TimeInterval = 600) throws -> String {
        let path = downloads + "/" + name
        try data.write(to: URL(filePath: path))
        try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSinceNow: -age)], ofItemAtPath: path)
        return path
    }

    /// Size, times, mode, inode and content of everything the browsers own, partial files included.
    func fingerprints() throws -> [String: String] {
        var result: [String: String] = [:]
        let files = FileManager.default.enumerator(atPath: Self.path(support))?.compactMap { Self.path(support) + "/" + ($0 as? String ?? "") } ?? []
        let partials = try FileManager.default.contentsOfDirectory(atPath: downloads).filter { $0.hasSuffix(".crdownload") }.map { downloads + "/" + $0 }
        for path in files + partials {
            var info = stat()
            guard lstat(path, &info) == 0 else { throw CocoaError(.fileReadUnknown) }
            let hash = info.st_mode & S_IFMT == S_IFREG
                ? SHA256.hash(data: try Data(contentsOf: URL(filePath: path))).map { String(format: "%02x", $0) }.joined() : ""
            result[path] = "\(hash) \(info.st_size) \(info.st_mtimespec) \(info.st_ctimespec) \(info.st_ino) \(info.st_mode)"
        }
        return result
    }

    /// A small SQLite connection for making fixtures.
    final class Database {
        enum Value { case int(Int64), text(String), blob(Data) }
        struct Failure: Error { var message: String }
        private var handle: OpaquePointer?

        init(_ file: URL) throws {
            guard sqlite3_open(file.path(percentEncoded: false), &handle) == SQLITE_OK else { throw failure }
        }
        deinit { sqlite3_close(handle) }

        private var failure: Failure { Failure(message: String(cString: sqlite3_errmsg(handle))) }

        func run(_ sql: String) throws {
            guard sqlite3_exec(handle, sql, nil, nil, nil) == SQLITE_OK else { throw failure }
        }

        func run(_ sql: String, _ values: [Value]) throws {
            var statement: OpaquePointer?
            guard sqlite3_prepare_v2(handle, sql, -1, &statement, nil) == SQLITE_OK else { throw failure }
            defer { sqlite3_finalize(statement) }
            let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
            for (index, value) in values.enumerated() {
                let position = Int32(index + 1)
                switch value {
                case .int(let number): sqlite3_bind_int64(statement, position, number)
                case .text(let text): sqlite3_bind_text(statement, position, text, Int32(text.utf8.count), transient)
                case .blob(let data): _ = data.withUnsafeBytes { sqlite3_bind_blob(statement, position, $0.baseAddress, Int32($0.count), transient) }
                }
            }
            guard sqlite3_step(statement) == SQLITE_DONE else { throw failure }
        }
    }
}
