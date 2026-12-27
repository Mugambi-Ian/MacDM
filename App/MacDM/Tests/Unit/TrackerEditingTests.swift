import Foundation
import MacDMModels
import MacDMTestSupport
import Testing
@testable import MacDM

@MainActor
struct TrackerEditingTests {
    private let first = "http://a.example.com/s3cret/announce", second = "udp://b.example.com:80/k3y"
    private let third = "https://c.example.com/announce"

    private func setUp(isPrivate: Bool = false) async -> (Fixture, InspectorModel, Job.ID) {
        let job = Job(kind: .torrent, name: "T", sources: [Source(url: URL(filePath: "/nonexistent/x.torrent"))],
                      destinationDirectory: "/nonexistent", status: .paused,
                      torrent: TorrentState(infoHash: String(repeating: "c3", count: 20), pieceLength: 10, pieceCount: 1, isPrivate: isPrivate,
                                            files: [TorrentFile(path: ["a"], length: 10)], trackers: [[first, second], [third]]))
        let fixture = Fixture()
        fixture.show([job])
        await fixture.queue.insert([job])
        fixture.model.selection = [job.id]
        let inspector = InspectorModel(app: fixture.model)
        inspector.show(job.id)
        return (fixture, inspector, job.id)
    }

    /// The model hears of a change through the queue's events, which the fixture does not follow.
    private func takeOver(_ fixture: Fixture, _ inspector: InspectorModel) async {
        for job in await fixture.queue.allJobs() { fixture.model.handle(.jobChanged(job)) }
        inspector.jobDidChange()
    }

    private func stored(_ fixture: Fixture) async -> [[String]] { await fixture.queue.allJobs().first?.torrent?.trackers ?? [] }

    private func row(_ inspector: InspectorModel, _ host: String) throws -> String {
        try #require(inspector.trackers.rows.first { $0.value.host == host }).id
    }

    // MARK: The list itself

    @Test func linesBecomeTiers() {
        #expect(TrackerList.tiers(" a \nb\r\n\n\n c\n") == [["a", "b"], ["c"]])
        #expect(TrackerList.tiers("\n \n").isEmpty)
    }

    @Test func aStepMovesWithinATierAndThenAcross() {
        typealias Place = TrackerList.Place
        func moved(_ tiers: [[String]], _ tier: Int, _ position: Int, up: Bool) -> [[String]]? {
            guard let result = TrackerList.moved(tiers, Place(tier: tier, position: position), up: up) else { return nil }
            #expect(result.tiers[result.place.tier][result.place.position] == tiers[tier][position])
            #expect(result.tiers.allSatisfy { !$0.isEmpty })
            return result.tiers
        }
        #expect(moved([["a", "b"], ["c"]], 0, 0, up: true) == nil)
        #expect(moved([["a", "b"], ["c"]], 0, 0, up: false) == [["b", "a"], ["c"]])
        #expect(moved([["a", "b"], ["c"]], 0, 1, up: false) == [["a"], ["b", "c"]])
        #expect(moved([["a", "b"], ["c"]], 1, 0, up: true) == [["a", "b", "c"]])
        #expect(moved([["a"], ["b"], ["c"]], 0, 0, up: false) == [["a", "b"], ["c"]])
        #expect(moved([["a"], ["b", "c"]], 1, 1, up: false) == [["a"], ["b"], ["c"]])
        #expect(moved([["a"], ["c"]], 1, 0, up: false) == nil)
        #expect(moved([["a"]], 3, 0, up: true) == nil)
    }

    // MARK: Through the inspector

    @Test func trackersAreAddedRemovedAndMovedAndThatIsUndone() async throws {
        let (fixture, inspector, _) = await setUp()
        let undo = UndoManager()
        undo.groupsByEvent = false
        inspector.undoManager = undo
        #expect(inspector.canEditTrackers)

        #expect(await inspector.addTrackers("https://d.example.com/x\n\nhttps://e.example.com/y"))
        #expect(await stored(fixture) == [[first, second], [third], ["https://d.example.com/x"], ["https://e.example.com/y"]])
        await takeOver(fixture, inspector)
        #expect(inspector.trackers.rows.compactMap(\.value.tier) == [1, 1, 2, 3, 4])

        await inspector.removeTrackers([try row(inspector, "d.example.com"), try row(inspector, "a.example.com")])
        #expect(await stored(fixture) == [[second], [third], ["https://e.example.com/y"]])
        await takeOver(fixture, inspector)

        inspector.trackerSelection = [try row(inspector, "c.example.com")]
        #expect(inspector.canMoveTracker(up: true) && inspector.canMoveTracker(up: false))
        await inspector.moveTracker(try row(inspector, "c.example.com"), up: true)
        #expect(await stored(fixture) == [[second, third], ["https://e.example.com/y"]])
        await takeOver(fixture, inspector)
        // The moved tracker stays selected, although its row is another one now.
        #expect(inspector.trackerSelection == [try row(inspector, "c.example.com")])

        #expect(undo.undoActionName == "Tracker Change")
        undo.undo()
        for _ in 0..<500 where await stored(fixture).count != 3 { try await Task.sleep(for: .milliseconds(10)) }
        #expect(await stored(fixture) == [[second], [third], ["https://e.example.com/y"]])
        #expect(undo.canRedo)
        undo.redo()
        for _ in 0..<500 where await stored(fixture).count != 2 { try await Task.sleep(for: .milliseconds(10)) }
        #expect(await stored(fixture) == [[second, third], ["https://e.example.com/y"]])
    }

    @Test func whatCannotBeAddedIsSaidWithoutTheAddress() async throws {
        let (fixture, inspector, _) = await setUp()
        #expect(await inspector.addTrackers("ftp://x.example.com/s3cret") == false)
        #expect(inspector.trackerProblem?.isEmpty == false && inspector.trackerProblem?.contains("s3cret") == false)
        #expect(await inspector.addTrackers(first) == false && inspector.trackerProblem?.contains("already") == true)
        #expect(await inspector.addTrackers(" \n") == false)
        #expect(await stored(fixture) == [[first, second], [third]])
    }

    @Test func addressesAreHiddenUntilAskedFor() async throws {
        let (fixture, inspector, _) = await setUp()
        #expect(inspector.shownAddresses.isEmpty)
        let row = try row(inspector, "a.example.com")
        await inspector.showAddresses([row, "dht"])
        #expect(inspector.shownAddresses == [row: first] && inspector.addressesAreShown([row]) && !inspector.addressesAreShown(["dht"]))
        await inspector.refresh()
        #expect(inspector.shownAddresses == [row: first])
        await inspector.toggleAddresses([row])
        #expect(inspector.shownAddresses.isEmpty)
        await inspector.copyAddresses([row, try self.row(inspector, "c.example.com")])
        #expect(fixture.system.copied == "\(first)\n\(third)" && inspector.shownAddresses.isEmpty)

        await inspector.showAddresses([row])
        inspector.show(nil)
        #expect(inspector.shownAddresses.isEmpty)
    }

    @Test func thoseOfAPrivateTorrentCannotBeChanged() async throws {
        let (fixture, inspector, _) = await setUp(isPrivate: true)
        #expect(!inspector.canEditTrackers)
        #expect(await inspector.addTrackers("https://d.example.com/x") == false)
        await inspector.removeTrackers([try row(inspector, "a.example.com")])
        #expect(await stored(fixture) == [[first, second], [third]])
        // Looking is allowed.
        await inspector.showAddresses([try row(inspector, "a.example.com")])
        #expect(inspector.shownAddresses.count == 1)
    }
}
