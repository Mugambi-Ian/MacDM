import XCTest

/// Smoke checks from spec/05 section 15. The app runs on its in-memory queue in a temporary directory.
@MainActor
final class SmokeTests: XCTestCase {
    private var directory: URL!
    private var app: XCUIApplication!

    override func setUp() async throws {
        continueAfterFailure = false
        directory = FileManager.default.temporaryDirectory.appending(path: "macdm-ui-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        app = XCUIApplication()
        app.launchEnvironment = ["MACDM_DATA_DIR": directory.path, "MACDM_DISABLE_SYSTEM_HOOKS": "1"]
    }

    override func tearDown() async throws {
        app.terminate()
        try? FileManager.default.removeItem(at: directory)
    }

    /// The arguments also override stored view state, so a test starts from the defaults.
    private func launch(sample: Bool = true, resetView: Bool = true) {
        app.launchArguments = ["-ApplePersistenceIgnoreState", "YES"]
        // Always the in-memory queue: the real one would contact the made-up hosts.
        app.launchArguments += ["-MacDMSampleData", sample ? "demo" : "0"]
        if resetView { app.launchArguments += ["-sidebarSelection", "all", "-tableSort", "", "-tableColumns", ""] }
        app.launch()
    }

    private var table: XCUIElement { app.outlines["jobTable"].exists ? app.outlines["jobTable"] : app.tables["jobTable"] }

    private func row(_ name: String) -> XCUIElement {
        table.staticTexts.matching(NSPredicate(format: "value BEGINSWITH %@ OR label BEGINSWITH %@", name, name)).firstMatch
    }

    private func downloadMenuItem(_ title: String) -> XCUIElement {
        app.menuBars.menuBarItems["Download"].menus.firstMatch.menuItems[title]
    }

    func testU2_contextMenuMatchesTheDownloadMenu() {
        launch()
        XCTAssertTrue(row("Finished Report.pdf").waitForExistence(timeout: 10))
        for (name, enabled, disabled) in [
            ("Finished Report.pdf", ["Open", "Download Again", "Remove"], ["Pause", "Resume", "Retry"]),
            ("Paused Installer.dmg", ["Resume", "Start Now", "Remove"], ["Open", "Pause", "Retry"]),
            ("Old Archive.zip", ["Retry", "Resume", "Download Again"], ["Open", "Pause"]),
        ] {
            // A right-click alone leaves the selection, which the menu bar follows, unchanged.
            row(name).click()
            row(name).rightClick()
            let menu = app.windows.firstMatch.menus.firstMatch
            XCTAssertTrue(menu.waitForExistence(timeout: 5), "no context menu for \(name)")
            for title in enabled { XCTAssertTrue(menu.menuItems[title].isEnabled, "\(name): \(title)") }
            for title in disabled { XCTAssertFalse(menu.menuItems[title].isEnabled, "\(name): \(title)") }
            app.typeKey(.escape, modifierFlags: [])
            app.menuBars.menuBarItems["Download"].click()
            for title in enabled { XCTAssertTrue(downloadMenuItem(title).isEnabled, "menu bar, \(name): \(title)") }
            for title in disabled { XCTAssertFalse(downloadMenuItem(title).isEnabled, "menu bar, \(name): \(title)") }
            app.typeKey(.escape, modifierFlags: [])
        }
    }

    func testU3_sortAndSidebarSelectionSurviveRelaunch() {
        launch(resetView: true)
        app.terminate()
        launch(resetView: false)
        app.typeKey("4", modifierFlags: .command)
        XCTAssertTrue(row("Finished Report.pdf").waitForExistence(timeout: 10))
        XCTAssertFalse(row("Paused Installer.dmg").exists)
        app.terminate()
        launch(resetView: false)
        XCTAssertTrue(row("Finished Report.pdf").waitForExistence(timeout: 10))
        XCTAssertFalse(row("Paused Installer.dmg").exists, "the Completed filter was not restored")
        app.typeKey("1", modifierFlags: .command)
    }

    func testU4_threeLinksAsMirrors() {
        launch(sample: false)
        app.typeKey("n", modifierFlags: .command)
        let links = app.sheets.textViews.firstMatch
        XCTAssertTrue(links.waitForExistence(timeout: 5))
        links.click()
        links.typeText("https://a.example.com/disc.iso\nhttps://b.example.com/disc.iso\nhttps://c.example.com/disc.iso")
        let mirrors = app.sheets.radioButtons["Mirrors of the first"]
        XCTAssertTrue(mirrors.waitForExistence(timeout: 5))
        mirrors.click()
        app.sheets.buttons["Add"].click()
        XCTAssertTrue(row("disc.iso").waitForExistence(timeout: 5))
        XCTAssertEqual(table.tableRows.count + table.outlineRows.count, 1)
        row("disc.iso").click()
        app.typeKey("i", modifierFlags: .command)
        let popover = app.popovers.firstMatch
        XCTAssertTrue(popover.waitForExistence(timeout: 5))
        XCTAssertEqual(popover.staticTexts.matching(NSPredicate(format: "value == 'Mirror'")).count, 2)
    }

    func testU6_removeCompletedThenUndo() {
        launch()
        let done = row("Finished Report.pdf")
        XCTAssertTrue(done.waitForExistence(timeout: 10))
        done.click()
        app.typeKey(.delete, modifierFlags: [])
        XCTAssertTrue(done.waitForNonExistence(timeout: 5))
        app.typeKey("z", modifierFlags: .command)
        XCTAssertTrue(done.waitForExistence(timeout: 5))
    }
}
