import Foundation
import MacDMModels
import Testing
@testable import MacDM

@MainActor
struct DeletedTests {
    private func path(_ name: String) -> String { "/nonexistent/macdm-tests/\(name)" }

    @Test func aDownloadWhoseFileIsGoneIsInItsOwnListOnly() async {
        let fixture = Fixture()
        fixture.show([fixture.job("a.zip", .completed, index: 1), fixture.job("b.mp4", .completed, index: 2),
                      fixture.job("c.mp4", .running, index: 3)])
        let model = fixture.model
        await model.checkFiles()
        #expect(model.deleted.isEmpty && fixture.names == ["a.zip", "b.mp4", "c.mp4"])

        fixture.system.gone = [path("a.zip")]
        await model.checkFiles()
        #expect(model.deleted.count == 1)
        #expect(fixture.names == ["b.mp4", "c.mp4"])
        #expect(model.badges[.all] == 2)
        for item in [SidebarItem.completed, .category(.archives)] {
            model.sidebar = item
            #expect(!fixture.names.contains("a.zip"))
        }
        model.sidebar = .deleted
        #expect(fixture.names == ["a.zip"])
        #expect(model.visible[0].row.isDeleted && model.visible[0].row.statusNote == "The file was moved or deleted")
        // Not a number to act on.
        #expect(model.badges[.deleted] == nil)
    }

    @Test func aFileThatIsBackIsADownloadAgain() async {
        let fixture = Fixture()
        fixture.show([fixture.job("a.zip", .completed)])
        fixture.system.gone = [path("a.zip")]
        await fixture.model.checkFiles()
        #expect(fixture.names.isEmpty)
        fixture.system.gone = []
        await fixture.model.checkFiles()
        #expect(fixture.names == ["a.zip"] && fixture.model.deleted.isEmpty && !fixture.model.visible[0].row.isDeleted)
    }

    @Test func onlyCompleteDownloadsCanBeDeleted() async {
        let fixture = Fixture()
        var failed = fixture.job("a.zip", .failed, index: 1)
        failed.finalPath = path("a.zip")
        fixture.show([failed, fixture.job("b.zip", .paused, index: 2)])
        fixture.system.gone = [path("a.zip"), path("b.zip")]
        await fixture.model.checkFiles()
        #expect(fixture.model.deleted.isEmpty && fixture.names == ["a.zip", "b.zip"])
    }

    @Test func downloadingItAgainTakesItOutOfTheDeleted() async {
        let fixture = Fixture()
        var job = fixture.job("a.zip", .completed)
        fixture.show([job])
        fixture.system.gone = [path("a.zip")]
        await fixture.model.checkFiles()
        #expect(fixture.model.deleted == [job.id])
        job.status = .queued
        job.finalPath = nil
        fixture.show([job])
        #expect(fixture.model.deleted.isEmpty && fixture.names == ["a.zip"] && !fixture.model.visible[0].row.isDeleted)
    }

    @Test func whatCameOutOfAnArchiveCountsForIt() async {
        let fixture = Fixture()
        var job = fixture.job("a.zip", .completed)
        job.extraction = ExtractionResult(folder: path("a"), problem: nil)
        fixture.show([job])
        fixture.system.gone = [path("a.zip")]
        await fixture.model.checkFiles()
        #expect(fixture.model.deleted.isEmpty)
        fixture.system.gone = [path("a.zip"), path("a")]
        await fixture.model.checkFiles()
        #expect(fixture.model.deleted == [job.id])
    }

    @Test func aRemovedDownloadIsForgotten() async {
        let fixture = Fixture()
        let job = fixture.job("a.zip", .completed)
        fixture.show([job])
        fixture.system.gone = [path("a.zip")]
        await fixture.model.checkFiles()
        fixture.model.handle(.jobRemoved(job.id))
        fixture.model.rebuild()
        #expect(fixture.model.deleted.isEmpty && fixture.model.membership[.deleted] == nil)
    }

    @Test func showingADeletedDownloadGoesToItsList() async {
        let fixture = Fixture()
        let job = fixture.job("a.zip", .completed)
        fixture.show([job, fixture.job("b.zip", .completed, index: 2)])
        fixture.system.gone = [path("a.zip")]
        await fixture.model.checkFiles()
        fixture.model.show([job.id])
        #expect(fixture.model.sidebar == .deleted && fixture.model.selection == [job.id])
    }

    @Test func theTreeLeavesTheDeletedOutToo() async {
        let fixture = Fixture()
        fixture.show([fixture.job("a.zip", .completed, index: 1), fixture.job("b.zip", .completed, index: 2)])
        fixture.model.listStyle = .tree
        fixture.system.gone = [path("a.zip")]
        await fixture.model.checkFiles()
        #expect(fixture.model.tree.flatMap(\.all).map(\.row.job.name) == ["b.zip"])
    }

    @Test func aDiskThatIsNotConnectedHasDeletedNothing() throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: "macdm-tests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let there = folder.appending(path: "there.bin").path(percentEncoded: false)
        #expect(FileManager.default.createFile(atPath: there, contents: Data([1])))
        let gone = folder.appending(path: "gone.bin").path(percentEncoded: false)
        let elsewhere = "/Volumes/macdm-tests-\(UUID().uuidString)/Films/a.mkv"
        #expect(WorkspaceActions.missing(among: [there, gone, elsewhere]) == [gone])
    }
}
