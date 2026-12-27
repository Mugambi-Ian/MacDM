import Foundation
import MacDMModels
import Testing

@testable import MacDMQueue

/// The owner's tracker list. That a running torrent takes it is tested with the real client in the app's tests.
struct TorrentTrackerTests {
    private static let hash = String(repeating: "7b", count: 20)

    private func draft(_ trackers: [[String]], isPrivate: Bool = false, paused: Bool = true) -> JobDraft {
        JobDraft(url: URL(filePath: "/nowhere/torrents/\(Self.hash).torrent"), origin: .manual, kind: .torrent, name: "t", startPaused: paused,
                 torrent: TorrentState(infoHash: Self.hash, pieceLength: 10, pieceCount: 10, isPrivate: isPrivate,
                                                  files: [TorrentFile(path: ["a.bin"], length: 100)], trackers: trackers))
    }

    private func trackers(_ rig: Rig, _ id: Job.ID) async -> [[String]]? {
        await rig.queue.allJobs().first { $0.id == id }?.torrent?.trackers
    }

    @Test func aTorrentThatIsNotRunningTakesTheList() async throws {
        let rig = try await Rig()
        let id = await rig.queue.add([draft([["http://a.example.com/1"], ["udp://b.example.com:80"]])])[0]
        let new = [["udp://c.example.com:81", " http://a.example.com/1 "], [], ["udp://c.example.com:81"]]
        #expect(try await rig.queue.setTrackers(id, new) == [["udp://c.example.com:81", "http://a.example.com/1"]])
        #expect(await trackers(rig, id) == [["udp://c.example.com:81", "http://a.example.com/1"]])
        #expect(await rig.queue.trackerAddresses(id) == [["udp://c.example.com:81", "http://a.example.com/1"]])
        #expect(await rig.queue.allJobs().first?.torrent?.hasEditedTrackers == true)
        await #expect(throws: TrackerListError.notATracker("ftp://x.example.com")) {
            try await rig.queue.setTrackers(id, [["ftp://x.example.com"]])
        }
        await #expect(throws: TrackerListError.notActive) { try await rig.queue.setTrackers(UUID(), []) }
        #expect(try await rig.queue.setTrackers(id, []) == [])
    }

    @Test func thoseOfAPrivateTorrentStay() async throws {
        let rig = try await Rig()
        let id = await rig.queue.add([draft([["http://a.example.com/1"]], isPrivate: true)])[0]
        await #expect(throws: TrackerListError.isPrivate) { try await rig.queue.setTrackers(id, [["http://b.example.com/"]]) }
        #expect(await trackers(rig, id) == [["http://a.example.com/1"]])
    }

    /// The client reports its state again and again: what was removed must not come back with it.
    @Test func whatTheClientReportsDoesNotUndoTheList() async throws {
        let rig = try await Rig()
        let first = [["http://a.example.com/1"], ["http://b.example.com/2"]]
        let id = await rig.queue.add([draft(first, paused: false)])[0]
        await eventually { rig.torrents.active == [id] }
        try await rig.queue.setTrackers(id, [["http://b.example.com/2"]])
        var state = try #require(rig.torrents.state.withLock { $0.started.last?.torrent })
        state.uploadedBytes = 9
        rig.torrents.send(.metadata(state), to: id)
        await eventually { await rig.queue.allJobs().first?.torrent?.uploadedBytes == 9 }
        #expect(await trackers(rig, id) == [["http://b.example.com/2"]])
    }
}
