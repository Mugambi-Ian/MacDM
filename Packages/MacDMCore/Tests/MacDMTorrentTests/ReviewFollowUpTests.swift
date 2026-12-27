import Foundation
import MacDMModels
import MacDMStore
import MacDMTestSupport
import Synchronization
import Testing
@testable import MacDMTorrent

// The second part of the review of the torrent client (docs/review-torrent.md). Each test failed before its fix.

private let noPeers = AnnounceResponse(interval: 1_800, peers: [])

@Suite(.serialized) struct ReviewFollowUpTests {
    // MARK: Trackers and web seeds nearby

    /// A torrent from the internet could make the client send requests to a router or to this Mac.
    @Test func trackersNearbyAreShownButNotAsked() async throws {
        let remote = "http://tracker.invalid/announce"
        let nearby = ["http://192.168.1.1/announce", "udp://10.0.0.1:80", "http://127.0.0.1:631/announce", "http://[fe80::1]/announce", "http://printer.local/a"]
        let tracker = FakeTracker { _, _ in noPeers }
        let client = try TestClient(environment: {
            $0.tracker = tracker
            $0.network.refusesNearby = true
        })
        let (job, _) = try await client.seed(TorrentFixture.single("near.bin", size: 100_000, trackers: [nearby + [remote], [nearby[0] + "?2"]]))
        await eventually { tracker.all.contains { $0.address == remote } }
        for _ in 0..<3 { await client.client.reannounce(job.id) }
        let rows = try #require(await client.client.torrentSnapshot(job.id)).trackers
        let refused = rows.filter { $0.status == .failed(TrackerSchedule.refusal) && $0.nextAnnounce == nil }
        #expect(rows.count == 7 && refused.count == 6)
        #expect(rows.first { $0.host == "tracker.invalid" }?.status == .working)

        // One the owner enters is asked, whatever else is on the list, and stays the owner's.
        let list = try #require(await client.client.trackerAddresses(job.id)), mine = "http://192.168.1.9/mine"
        _ = try await client.client.setTrackers(job.id, list + [[mine]])
        await eventually { tracker.all.contains { $0.address == mine } }
        let state = await client.client.session(job.id)?.state()
        #expect(state?.ownTrackers == [mine])
        await client.client.shutDown()
        #expect(Set(tracker.all.map(\.address)) == [remote, mine])

        var restarted = job
        restarted.torrent = state
        let again = FakeTracker { _, _ in noPeers }
        let second = try TestClient(folder: client.folder, environment: {
            $0.tracker = again
            $0.network.refusesNearby = true
        })
        _ = second.client.start(restarted, resume: true)
        await eventually { Set(again.all.map(\.address)) == [remote, mine] }
        await second.client.shutDown()
        #expect(Set(again.all.map(\.address)) == [remote, mine])
    }

    /// Somebody's own network, with its own tracker.
    @Test func aTorrentOfTheLocalNetworkUsesItsTrackers() async throws {
        let tracker = FakeTracker { _, _ in noPeers }
        let client = try TestClient(environment: {
            $0.tracker = tracker
            $0.network.refusesNearby = true
        })
        _ = try await client.seed(TorrentFixture.single("lan.bin", size: 100_000, trackers: [["http://192.168.1.1/a"], ["udp://nas.local:6969"]]))
        await eventually { Set(tracker.all.map(\.address)).count == 2 }
        await client.client.shutDown()
    }

    @Test func webSeedsNearbyBelongToTorrentsNearby() {
        func isRefused(_ trackers: [[String]], own: [String] = []) -> Bool {
            TrackerSchedule(trackers, own: own, refusesNearby: true).isRefused(webSeed: "http://192.168.1.5/f/")
        }
        #expect(isRefused([]) && isRefused([["http://a.test/a"], ["http://10.0.0.1/a"]]))
        #expect(isRefused([["http://10.0.0.1/a"]], own: ["http://10.0.0.1/a"]))
        #expect(!isRefused([["http://10.0.0.1/a"]]))
        #expect(!TrackerSchedule([], refusesNearby: true).isRefused(webSeed: "http://a.test/f/"))
    }

    @Test func aTrackerCannotRedirectToThisMac() async throws {
        let tracker = try await TorrentTracker.start()
        let policy = NetworkPolicy.loopback(allowsHost: { _ in true })
        let client = TrackerClient(session: {
            LoopbackGuard.install(in: $0)
            RemoteStandIn.install(in: $0)
        }, policy: policy, time: .make(ContinuousClock()), userAgent: "Test")
        let request = AnnounceRequest(infoHash: Digest20(Data(repeating: 1, count: 20))!, peerID: .random(), port: 9, uploaded: 0, downloaded: 0, left: 1,
                                      event: .started, key: 1)
        let address = RemoteStandIn.url("announce", ["to": tracker.httpURL + "?" + "info_hash=%01%01%01%01%01%01%01%01%01%01%01%01%01%01%01%01%01%01%01%01"
            + "&peer_id=-XX0001-aaaaaaaaaaaa&port=9&uploaded=0&downloaded=0&left=1&compact=1&event=started"]).absoluteString
        await #expect(throws: TrackerError.self) { try await client.announce(request, to: address) }
        #expect(tracker.announces().isEmpty)
    }
}
