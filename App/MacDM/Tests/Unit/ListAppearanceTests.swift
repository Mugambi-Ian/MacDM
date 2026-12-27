import AppKit
import MacDMModels
import SwiftUI
import Testing
@testable import MacDM

@MainActor
struct ListAppearanceTests {
    @Test(arguments: [(0, "0 KB"), (1, "1 byte"), (999, "999 bytes"), (1_000, "1 KB"), (1_500_000, "1.5 MB"),
                      (4_400_000_000, "4.4 GB"), (5_000_000_000_000, "5 TB")] as [(Int64, String)])
    func sizesAreWrittenAsInTheFinder(_ count: Int64, _ text: String) {
        #expect(ByteCount.text(count) == text && Format.bytes(count) == text)
        #expect(Format.speed(Double(count)) == text + "/s")
    }

    @Test func addedIsCompact() throws {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = .current
        let now = try #require(calendar.date(from: DateComponents(year: 2026, month: 6, day: 20, hour: 12)))
        func added(_ ago: TimeInterval) -> String { Format.added(now.addingTimeInterval(-ago), now: now, calendar: calendar) }
        #expect([-5, 0, 9, 10, 59, 60, 3_599, 3_600, 86_399].map(added)
            == ["now", "now", "now", "10 sec ago", "50 sec ago", "1 min ago", "59 min ago", "1 hr ago", "23 hr ago"])
        #expect(added(3 * 86_400).contains("17") && !added(3 * 86_400).contains("2026"))
        #expect(added(300 * 86_400).contains("25"))
        #expect(Format.relative(now.addingTimeInterval(-120), now: now) == "2 minutes ago")
        // The clock of the views is a little behind.
        #expect(Format.ago(now.addingTimeInterval(5), now: now) == "now" && Format.ago(now.addingTimeInterval(-120), now: now) == "2 minutes ago")
    }

    /// Every date is measured from the clock, not from when its row happened to be drawn.
    @Test func datesChangeOnlyWithTheClock() {
        let start = Date(timeIntervalSince1970: 1_000_000)
        let clock = RelativeClock(now: start)
        let dates = [start, start.addingTimeInterval(0.5)]
        #expect(Set(dates.map { Format.added($0, now: clock.now) }) == ["now"])
        clock.tick(start.addingTimeInterval(15))
        #expect(Set(dates.map { Format.added($0, now: clock.now) }) == ["10 sec ago"])
    }

    @Test func theRemovalChoicesKeepAnUnusualNumber() {
        #expect(RemovalChoice.days(including: 0).first == 0 && RemovalChoice.days(including: 45).contains(45))
        #expect(RemovalChoice.days(including: 7).count == 7)
        #expect([0, 1, 45].map(RemovalChoice.title) == ["Never", "After 1 day", "After 45 days"])
    }

    @Test func aFolderIsShownByName() {
        #expect(FolderLabel.name("/nonexistent/a/b/Long Name") == "Long Name")
        #expect(FolderLabel.name("/") != "")
    }

    /// The table in the width the default window leaves it beside the sidebar.
    @Test func theDefaultColumnsShowTheirContentWhole() throws {
        let fixture = Fixture()
        #expect(try table(fixture).usesAlternatingRowBackgroundColors == false)
        fixture.show([fixture.job("a.bin", .running)])
        let table = try table(fixture)
        #expect(table.usesAlternatingRowBackgroundColors)
        let font = NSFont.monospacedDigitSystemFont(ofSize: NSFont.systemFontSize, weight: .regular)
        let samples = [TableColumnID.title(.size): "999.9 MB of 999.9 MB", TableColumnID.title(.speed): "999.9 MB/s",
                       TableColumnID.title(.timeLeft): "23 hr, 59 min", TableColumnID.title(.added): "50 min ago"]
        let visible = table.tableColumns.filter { !$0.isHidden }
        for (title, sample) in samples {
            let column = try #require(visible.first { $0.title == title })
            let needed = (sample as NSString).size(withAttributes: [.font: font]).width
            #expect(column.width >= needed + 4, "\(title): \(column.width) of \(needed)")
        }
        let total = visible.reduce(0) { $0 + $1.width + table.intercellSpacing.width }
        #expect(total <= 800, "\(visible.map { "\($0.title) \($0.width)" }) spacing \(table.intercellSpacing.width)")
    }

    @Test func theNetworkSwitchesOfTorrentsAreInTheSettings() {
        let fixture = Fixture()
        #expect(fixture.model.settings.torrentLSDEnabled && fixture.model.settings.torrentUTPEnabled)
        fixture.model.setting(\.torrentLSDEnabled).wrappedValue = false
        fixture.model.setting(\.torrentUTPEnabled).wrappedValue = false
        #expect(!fixture.model.settings.torrentLSDEnabled && !fixture.model.settings.torrentUTPEnabled)
        draw(TorrentSettingsView(model: fixture.model))
        draw(GeneralSettingsView(model: fixture.model))
    }

    private func table(_ fixture: Fixture) throws -> NSTableView {
        let host = NSHostingView(rootView: JobTable(model: fixture.model).frame(width: 800, height: 500))
        host.frame = NSRect(x: 0, y: 0, width: 800, height: 500)
        host.layoutSubtreeIfNeeded()
        func find(_ view: NSView) -> NSTableView? { view as? NSTableView ?? view.subviews.lazy.compactMap(find).first }
        return try #require(find(host))
    }
}
