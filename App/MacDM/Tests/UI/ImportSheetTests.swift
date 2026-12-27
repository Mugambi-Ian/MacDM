import AppKit
import CryptoKit
import XCTest

/// U10: the import sheet on a made-up HyperDM folder. Nothing here reads the real one.
@MainActor
final class ImportSheetTests: XCTestCase {
    private var directory: URL!
    private var app: XCUIApplication!

    override func setUp() async throws {
        continueAfterFailure = false
        directory = FileManager.default.temporaryDirectory.appending(path: "macdm-ui-\(UUID().uuidString)")
        try writeFixture()
        app = XCUIApplication()
        app.launchEnvironment = [
            "MACDM_DATA_DIR": directory.appending(path: "data").path,
            "MACDM_HYPERDM_DIR": directory.appending(path: "hyperdm").path,
            "MACDM_IMPORT_HOME": directory.appending(path: "home").path,
            "MACDM_DISABLE_SYSTEM_HOOKS": "1",
        ]
        app.launchArguments = ["-ApplePersistenceIgnoreState", "YES"]
    }

    override func tearDown() async throws {
        app.terminate()
        try? FileManager.default.removeItem(at: directory)
    }

    /// One download to continue, one to start again, one to skip.
    private func writeFixture() throws {
        let hyperdm = directory.appending(path: "hyperdm")
        let downloads = directory.appending(path: "files")
        for folder in [hyperdm, downloads, directory.appending(path: "data")] {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        }
        let size = 4_194_304
        let address = "https://files.example.com/continue"
        let jobs = [("continue.rar", address), ("fresh.rar", "https://files.example.com/fresh"),
                    ("skip.rar", "ftp://files.example.com/skip")].map { name, url in
            ["id": UUID().uuidString, "name": name, "url": url, "dest": downloads.path, "size": size,
             "status": ["kind": "paused"]] as [String: Any]
        }
        try JSONSerialization.data(withJSONObject: ["jobs": jobs, "settings": [String: Any]()])
            .write(to: hyperdm.appending(path: "state.json"))

        let hash = SHA256.hash(data: Data(address.utf8)).prefix(4).map { String(format: "%02x", $0) }.joined()
        let part = downloads.appending(path: "continue.rar.\(hash).part")
        let meta = downloads.appending(path: "continue.rar.\(hash).meta")
        try Data(repeating: 1, count: size).write(to: part)
        var encoded = Data()
        func integer(_ value: Int) { withUnsafeBytes(of: UInt64(value).littleEndian) { encoded.append(contentsOf: $0) } }
        func string(_ text: String) {
            integer(text.utf8.count)
            encoded.append(contentsOf: text.utf8)
        }
        string(address)
        encoded.append(1)
        integer(size)
        encoded.append(1)
        string("\"fixture\"")
        encoded.append(0)
        string("\(downloads.path)/continue.rar")
        integer(1)
        for value in [0, size, size / 2] { integer(value) }
        try encoded.write(to: meta)
        // A file changed a moment ago is not trusted.
        for file in [part, meta] {
            try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSinceNow: -600)],
                                                  ofItemAtPath: file.path)
        }
    }

    private func text(beginning prefix: String) -> XCUIElement {
        app.sheets.staticTexts
            .matching(NSPredicate(format: "value CONTAINS %@ OR label CONTAINS %@", prefix, prefix)).firstMatch
    }

    func testU10_theSheetShowsTheThreeResultKinds() throws {
        try XCTSkipIf(!NSRunningApplication.runningApplications(withBundleIdentifier: "com.hyperdm.hdm").isEmpty,
                      "With HyperDM running nothing can be continued.")
        app.launch()
        // The first launch brings the welcome window; the sheet is opened by itself.
        let welcome = app.windows["Welcome to MacDM"]
        XCTAssertTrue(welcome.waitForExistence(timeout: 10))
        welcome.buttons["Not Now"].click()
        app.menuBars.menuBarItems["File"].click()
        app.menuBars.menuItems["Import from Download Manager…"].click()
        XCTAssertTrue(app.sheets.buttons["Import"].waitForExistence(timeout: 10))
        XCTAssertTrue(text(beginning: "Import and continue from").waitForExistence(timeout: 5))
        XCTAssertTrue(text(beginning: "start from the beginning").exists)
        XCTAssertTrue(text(beginning: "Skip").exists)
        app.sheets.buttons["Cancel"].click()
        XCTAssertFalse(app.sheets.firstMatch.waitForExistence(timeout: 2))
    }

    /// Every step can be passed over, and the window does not come back by itself.
    func testTheWelcomeWindowComesOnce() {
        app.launch()
        let welcome = app.windows["Welcome to MacDM"]
        XCTAssertTrue(welcome.waitForExistence(timeout: 10))
        welcome.buttons["Continue"].click()
        XCTAssertTrue(welcome.buttons["Import"].waitForExistence(timeout: 10))
        welcome.buttons["Not Now"].click()
        welcome.buttons["Continue"].click()
        welcome.buttons["Done"].click()
        XCTAssertFalse(welcome.waitForExistence(timeout: 2))
        app.terminate()
        app.launch()
        XCTAssertTrue(app.windows["MacDM"].waitForExistence(timeout: 10))
        XCTAssertFalse(app.windows["Welcome to MacDM"].waitForExistence(timeout: 3))
    }
}
