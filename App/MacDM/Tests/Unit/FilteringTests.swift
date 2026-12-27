import Foundation
import MacDMModels
import Testing
@testable import MacDM

@MainActor
struct FilteringTests {
    @Test func libraryFiltersAndBadges() {
        let fixture = Fixture()
        fixture.show([
            fixture.job("a.zip", .completed, index: 1), fixture.job("b.mp4", .running, index: 2),
            fixture.job("c.mp4", .queued, index: 3), fixture.job("d.pdf", .paused, index: 4),
            fixture.job("e.pdf", .waiting, index: 5), fixture.job("f.dmg", .failed, index: 6),
            fixture.job("g.zip", .processing, index: 7),
        ])
        let model = fixture.model
        #expect(model.badges[.all] == 7)
        #expect(model.badges[.active] == 2)
        #expect(model.badges[.queued] == 3)
        #expect(model.badges[.failed] == 1)
        #expect(model.badges[.completed] == nil)
        // Category badges leave completed downloads out.
        #expect(model.badges[.category(.archives)] == 1)
        #expect(model.badges[.category(.video)] == 2)
        model.sidebar = .queued
        #expect(fixture.names == ["c.mp4", "d.pdf", "e.pdf"])
        model.sidebar = .category(.archives)
        #expect(fixture.names == ["a.zip", "g.zip"])
        model.sidebar = .completed
        #expect(fixture.names == ["a.zip"])
    }

    @Test func membershipFollowsStatusChanges() {
        let fixture = Fixture()
        var job = fixture.job("a.mp4", .running)
        fixture.show([job])
        fixture.model.sidebar = .active
        #expect(fixture.names == ["a.mp4"])
        job.status = .paused
        fixture.show([job])
        #expect(fixture.names.isEmpty)
        #expect(fixture.model.badges[.queued] == 1)
    }

    @Test func searchIgnoresCaseAndDiacriticsAndLooksAtHostAndURL() {
        let fixture = Fixture()
        fixture.show([
            fixture.job("Résumé.pdf", index: 1),
            fixture.job("other.bin", index: 2, host: "mirror.example.org"),
        ])
        fixture.model.searchText = "resume"
        #expect(fixture.names == ["Résumé.pdf"])
        fixture.model.searchText = "EXAMPLE.ORG"
        #expect(fixture.names == ["other.bin"])
        fixture.model.searchText = "/other"
        #expect(fixture.names == ["other.bin"])
        fixture.model.searchText = "nothing"
        #expect(fixture.names.isEmpty)
    }

    @Test func queueOrderIsStartOrder() {
        let fixture = Fixture()
        fixture.show([
            fixture.job("second", index: 1), fixture.job("third", index: 2),
            fixture.job("first", index: 3, priority: 1),
        ])
        #expect(fixture.names == ["first", "second", "third"])
    }

    @Test func sortsByColumnAndReturnsToQueueOrder() {
        let fixture = Fixture()
        fixture.show([
            fixture.job("file10", index: 1, total: 5), fixture.job("file9", index: 2, total: 50),
            fixture.job("File1", index: 3, total: nil),
        ])
        fixture.model.sort = TableSort(column: .name)
        #expect(fixture.names == ["File1", "file9", "file10"])
        fixture.model.sort = TableSort(column: .size, ascending: false)
        #expect(fixture.names == ["file9", "file10", "File1"])
        fixture.model.sort = .queueOrder
        #expect(fixture.names == ["file10", "file9", "File1"])
    }

    @Test func sortAndSidebarRoundTripThroughTheirStoredForm() {
        for column in SortColumn.allCases {
            let sort = TableSort(column: column, ascending: false)
            #expect(TableSort(rawValue: sort.rawValue) == sort)
        }
        #expect(TableSort(rawValue: "") == .queueOrder)
        #expect(TableSort(rawValue: "bogus:a").column == nil)
        for item in SidebarItem.filters + Category.allCases.map(SidebarItem.category) {
            #expect(SidebarItem(rawValue: item.rawValue) == item)
        }
    }

    /// Ten times the downloads take about ten times as long. Compared with work in the same run, so
    /// that a busy Mac does not matter; anything that looks at every pair would take a hundred times.
    @Test func fiveThousandJobsFilterQuickly() {
        func best(_ count: Int) -> Duration {
            let jobs = SampleData.jobs(count, directory: "/nonexistent")
            return (0..<3).map { _ in
                let fixture = Fixture()
                let elapsed = ContinuousClock().measure {
                    fixture.show(jobs)
                    fixture.model.sidebar = .completed
                    fixture.model.sidebar = .all
                }
                #expect(fixture.model.visible.count == count)
                return elapsed
            }.min()!
        }
        // Other work can only make a time longer, so a slow figure is not believed at once.
        var (short, long) = (best(500), best(5_000))
        for _ in 0..<10 where long / short >= 40 { (short, long) = (min(short, best(500)), min(long, best(5_000))) }
        let ratio = long / short
        #expect(ratio < 40, "10 times the downloads took \(ratio) times as long")
    }
}
