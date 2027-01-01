import Foundation
import MacDMModels
import Testing
@testable import MacDM

@MainActor
struct FolderTreeTests {
    private let ids = (0..<8).map { _ in UUID() }

    private func build(_ directories: [String], home: String = "/Users/someone") -> [FolderNode] {
        FolderTree.build(directories.enumerated().map { (id: ids[$0.offset], directory: $0.element) }, home: home)
    }

    @Test func oneFolderIsOneRowNamedFromHome() {
        let tree = build(["/Users/someone/Downloads", "/Users/someone/Downloads/"])
        #expect(tree == [FolderNode(path: "/Users/someone/Downloads", title: "~/Downloads", jobs: [ids[0], ids[1]])])
    }

    @Test func foldersInAFolderThatHoldsDownloadsAreUnderIt() {
        let tree = build(["/Users/someone/Downloads/Video", "/Users/someone/Downloads", "/Users/someone/Downloads/Music"])
        #expect(tree.count == 1 && tree[0].title == "~/Downloads" && tree[0].jobs == [ids[1]])
        #expect(tree[0].folders.map(\.title) == ["Music", "Video"])
        #expect(tree[0].folders.map(\.path) == ["/Users/someone/Downloads/Music", "/Users/someone/Downloads/Video"])
        #expect(tree[0].count == 3)
    }

    @Test func whatAllHaveInCommonIsNotARow() {
        let tree = build(["/Users/someone/Downloads/a", "/Users/someone/Movies"])
        #expect(tree.map(\.title) == ["~/Downloads/a", "~/Movies"])
        #expect(tree.map(\.path) == ["/Users/someone/Downloads/a", "/Users/someone/Movies"])
    }

    @Test func foldersThatOnlyLeadFurtherAreJoined() {
        let tree = build(["/Users/someone/Downloads", "/Users/someone/Downloads/a/b/c", "/Users/someone/Downloads/a/b/c/d"])
        #expect(tree[0].folders.map(\.title) == ["a/b/c"])
        #expect(tree[0].folders[0].path == "/Users/someone/Downloads/a/b/c")
        #expect(tree[0].folders[0].folders.map(\.title) == ["d"])
    }

    /// A folder that the owner made is a row of its own, empty or not, and is not joined away.
    @Test func aFolderTheOwnerMadeIsARowAlsoWhileItIsEmpty() {
        let items = [(id: ids[0], directory: "/Users/someone/Downloads/roms")]
        var tree = FolderTree.build(items, made: ["/Users/someone/Downloads/roms/PS5"], home: "/Users/someone")
        #expect(tree.map(\.title) == ["~/Downloads/roms"])
        #expect(tree[0].folders == [FolderNode(path: "/Users/someone/Downloads/roms/PS5", title: "PS5")])
        #expect(tree[0].count == 1)

        // What is in a folder below it does not hide it.
        tree = FolderTree.build([(id: ids[0], directory: "/d/made/a/b")], made: ["/d/made"], home: "/Users/someone")
        #expect(tree.map(\.title) == ["/d/made"])
        #expect(tree[0].folders.map(\.title) == ["a/b"])

        // Alone, with no download anywhere.
        tree = FolderTree.build([], made: ["/Users/someone/Downloads/new"], home: "/Users/someone")
        #expect(tree == [FolderNode(path: "/Users/someone/Downloads/new", title: "~/Downloads/new")])
    }

    @Test func otherDisksKeepTheirWholePath() {
        let tree = build(["/Volumes/Disk/Films", "/Users/someone/Downloads"])
        #expect(tree.map(\.title) == ["~/Downloads", "/Volumes/Disk/Films"])
    }

    @Test func theHomeFolderAndTheTopOfTheDisk() {
        #expect(build(["/Users/someone", "/Users/someone/Downloads"]).map(\.title) == ["someone"])
        #expect(build(["/", "/tmp"]).map(\.title) == ["/"])
        #expect(build([]).isEmpty)
    }

    @Test func namesAreInTheOrderOfTheFinder() {
        let tree = build(["/d/File 10", "/d/File 2", "/d/apple", "/d"])
        #expect(tree[0].folders.map(\.title) == ["apple", "File 2", "File 10"])
    }

    @Test func aFolderHasTheSameIDEachTimeAndNoOthers() {
        #expect(FolderTree.id(ofFolder: "/a") == FolderTree.id(ofFolder: "/a"))
        #expect(FolderTree.id(ofFolder: "/a") != FolderTree.id(ofFolder: "/b"))
    }

    @Test func aFinishedDownloadIsWhereItsFileIs() {
        let fixture = Fixture()
        var job = fixture.job("a.zip", .running)
        job.destinationDirectory = "/Users/someone/Downloads/"
        #expect(FolderTree.directory(of: job) == "/Users/someone/Downloads")
        job.status = .completed
        job.finalPath = "/Users/someone/Archives/a.zip"
        #expect(FolderTree.directory(of: job) == "/Users/someone/Archives")
    }

    // MARK: In the model

    private func jobs(_ fixture: Fixture) -> [Job] {
        var first = fixture.job("a.mp4", .running, index: 1, total: 1_000)
        first.destinationDirectory = "/nonexistent/macdm-tests/Video"
        var second = fixture.job("b.mp4", .paused, index: 2, total: 500)
        second.destinationDirectory = "/nonexistent/macdm-tests/Video"
        let third = fixture.job("c.zip", .queued, index: 3, total: 200)
        return [first, second, third]
    }

    @Test func theTreeIsBuiltOnlyWhenItIsShown() {
        let fixture = Fixture()
        fixture.show(jobs(fixture))
        let model = fixture.model
        #expect(model.tree.isEmpty && model.folders.isEmpty)
        model.listStyle = .tree
        #expect(model.tree.map(\.title) == ["/nonexistent/macdm-tests"])
        #expect(model.tree[0].jobs.map(\.row.job.name) == ["c.zip"])
        #expect(model.tree[0].folders.map(\.title) == ["Video"])
        #expect(model.tree[0].folders[0].jobs.map(\.row.job.name) == ["a.mp4", "b.mp4"])
        #expect(model.tree[0].all.count == 3 && model.tree[0].totalBytes == 1_700)
        #expect(model.tree[0].folders[0].countText == "2 downloads")
        // The flat list is still what the filters and the search work on.
        #expect(fixture.names == ["a.mp4", "b.mp4", "c.zip"])
        model.listStyle = .list
        #expect(model.tree.isEmpty && model.folders.isEmpty)
    }

    @Test func theTreeFollowsTheFilterAndTheSearch() {
        let fixture = Fixture()
        fixture.show(jobs(fixture))
        let model = fixture.model
        model.listStyle = .tree
        model.searchText = "mp4"
        #expect(model.tree.map(\.title) == ["/nonexistent/macdm-tests/Video"])
        model.searchText = ""
        model.sidebar = .active
        #expect(model.tree.flatMap(\.all).map(\.row.job.name) == ["a.mp4"])
    }

    @Test func aSelectedFolderStandsForWhatIsInIt() throws {
        let fixture = Fixture()
        let all = jobs(fixture)
        fixture.show(all)
        let model = fixture.model
        model.listStyle = .tree
        let video = try #require(model.tree.first?.folders.first)
        model.tableSelection = [video.id]
        #expect(model.selection == [all[0].id, all[1].id])
        #expect(model.selectionItems.map(\.id) == [all[0].id, all[1].id])
        // A download that comes into the folder is selected with it.
        var fourth = fixture.job("d.mp4", .queued, index: 4)
        fourth.destinationDirectory = "/nonexistent/macdm-tests/Video"
        fixture.show([fourth])
        #expect(model.selection == [all[0].id, all[1].id, fourth.id] && model.tableSelection == [video.id])
        // Selecting downloads from elsewhere, as a command does, shows in the table.
        model.selection = [all[2].id]
        #expect(model.tableSelection == [all[2].id])
        // Back in the list no folder is left selected.
        model.tableSelection = [video.id]
        model.listStyle = .list
        #expect(model.tableSelection.isEmpty && model.selection.isEmpty)
    }

    @Test func aDownloadThatIsSavedElsewhereMovesInTheTree() {
        let fixture = Fixture()
        var all = jobs(fixture)
        fixture.show(all)
        let model = fixture.model
        model.listStyle = .tree
        all[2].destinationDirectory = "/nonexistent/macdm-tests/Video"
        fixture.show([all[2]])
        #expect(model.tree.map(\.title) == ["/nonexistent/macdm-tests/Video"])
        #expect(model.tree[0].jobs.count == 3)
    }

    @Test func foldersOpenAndCloseAndStayThatWay() throws {
        let fixture = Fixture()
        fixture.show(jobs(fixture))
        let model = fixture.model
        model.listStyle = .tree
        let top = try #require(model.tree.first)
        let video = try #require(top.folders.first)
        #expect(model.isExpanded(top) && model.isExpanded(video))
        // Double-click and Return on a folder close it, and open it again.
        model.activateRows([video.id])
        #expect(!model.isExpanded(video) && model.isExpanded(top))
        model.activateRows([video.id])
        #expect(model.isExpanded(video))
        model.collapseAll()
        #expect(!model.isExpanded(top) && !model.isExpanded(video))
        // The folders are made again with every change; what was closed stays closed.
        fixture.show([fixture.job("e.zip", .queued, index: 5)])
        #expect(try !model.isExpanded(#require(model.tree.first)))
        model.expandAll()
        #expect(try model.isExpanded(#require(model.tree.first)))
    }

    @Test func theChoiceIsKept() throws {
        let suite = "macdm-tests-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        func model() -> AppModel {
            let store = SampleSettingsStore(Settings())
            let queue = SampleQueue(settings: store, simulates: false)
            return AppModel(services: AppServices(queue: queue, settings: store, sample: queue), defaults: defaults)
        }
        // A new installation shows the tree; the choice of the list is kept as well.
        let new = model()
        #expect(new.listStyle == .tree)
        new.listStyle = .list
        let first = model()
        #expect(first.listStyle == .list && Fixture().model.listStyle == .list)
        first.listStyle = .tree
        first.handle(.jobChanged(Job(name: "a", sources: [Source(url: URL(string: "https://files.example.com/a")!)],
                                     destinationDirectory: "/nonexistent/macdm-tests")))
        first.rebuild()
        first.collapseAll()
        let second = model()
        #expect(second.listStyle == .tree && second.collapsedFolders == ["/nonexistent/macdm-tests"])
    }
}
