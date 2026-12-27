import Foundation
import MacDMModels
import MacDMTestSupport
@testable import MacDMTorrent
import Testing
@testable import MacDM

/// "Add Peer…" and "Ban Peer", and trackers that are listed but never asked.
@MainActor
@Suite(.serialized)
struct PeerCommandTests {
    @Test func whatIsTypedIsChecked() {
        func entry(_ address: String, _ port: String) -> PeerEntry {
            var entry = PeerEntry()
            entry.port = port
            entry.address = address
            return entry
        }
        #expect(PeerEntry().problem == nil && PeerEntry().value == nil)
        #expect(entry(" 203.0.113.7 ", "6881").value.map { "\($0.address) \($0.port)" } == "203.0.113.7 6881")
        #expect(entry("2001:db8::7", "1").value != nil && entry("[2001:db8::7]", "65535").value != nil)
        for bad in ["peer.example.com", "1.2.3", "1", "1.2.3.256", "fe80::1%en0", "203.0.113.7:5"] {
            #expect(entry(bad, "1").value == nil && entry(bad, "1").problem != nil, "\(bad)")
        }
        for bad in ["0", "65536", "-1", "x", "99999999999999999999"] {
            #expect(entry("203.0.113.7", bad).value == nil && entry("203.0.113.7", bad).problem != nil, "\(bad)")
        }
        #expect(entry("203.0.113.7", "").problem == nil && entry("203.0.113.7", "").value == nil)
        // Pasted with its port.
        #expect(entry("203.0.113.7:6881", "") == entry("203.0.113.7", "6881"))
        #expect(entry("[2001:db8::7]:6881", "") == entry("2001:db8::7", "6881"))
    }

    @Test func aBanCountsAddressesAndNotPorts() {
        #expect(PeerBan(["203.0.113.7:1", "203.0.113.7:2"])?.title == "Ban 203.0.113.7?")
        #expect(PeerBan(["203.0.113.7:1", "[2001:db8::7]:2"])?.title == "Ban 2 peers?")
        #expect(PeerBan([]) == nil)
    }

    @Test func aTrackerThatIsNotAskedSaysWhy() {
        #expect(TrackerValue.refusal == TrackerSchedule.refusal, "the client words it differently now")
        let fixture = Fixture()
        var job = fixture.job("film", .running)
        job.kind = .torrent
        job.torrent = TorrentState(infoHash: String(repeating: "c3", count: 20), pieceLength: 100, pieceCount: 10,
                                   trackers: [["http://t.example.com/a"], ["http://192.168.1.20/a"]])
        fixture.show([job])
        fixture.model.selection = [job.id]
        let inspector = InspectorModel(app: fixture.model)
        inspector.show(job.id)
        inspector.apply(TorrentProgress(jobID: job.id, phase: .downloading, trackers: [
            .init(host: "t.example.com", tier: 0, status: .working, nextAnnounce: nil, peersReturned: 0),
            .init(host: "192.168.1.20", tier: 1, status: .failed(TrackerSchedule.refusal), nextAnnounce: nil, peersReturned: 0)]))
        let row = inspector.trackers.rows.first { $0.value.host == "192.168.1.20" }
        #expect(row?.value.state == .refused && row?.value.status == "Not asked")
        #expect(inspector.trackerReason?.hasPrefix("192.168.1.20: Not contacted") == true)
        inspector.trackerSelection = Set(inspector.trackers.rows.filter { $0.value.host == "t.example.com" }.map(\.id))
        #expect(inspector.trackerReason == nil)
    }

    @Test func aPeerIsAddedBannedAndLetInAgain() async throws {
        let fixture = TorrentFixture.single("known.bin", size: 1_600_000, seed: 6, pieceLength: 32_768, trackers: [])
        let seeder = try OtherClient()
        try await seeder.seed(fixture)
        let port = Int(try #require(seeder.client.portStatus.listening))
        let app = try LiveApp()
        await app.launchForTorrents {
            $0.limitEnabled = true
            $0.globalLimit = 60_000
        }
        let id = try await app.add(JobDraft(url: try app.torrentFile(fixture), origin: .manual))
        await app.waitFor(.running, id)
        app.model.selection = [id]
        let inspector = InspectorModel(app: app.model)
        func refresh(until condition: () -> Bool) async throws {
            for _ in 0..<600 where !condition() {
                await inspector.refresh()
                try await Task.sleep(for: .milliseconds(50))
            }
            #expect(condition())
        }
        try await refresh { inspector.addPeerRefusal == nil }
        #expect(inspector.peers.rows.isEmpty)

        var entry = PeerEntry()
        entry.address = "127.0.0.1:\(port)"
        #expect(await inspector.addPeer(entry) && inspector.peerProblem == nil)
        try await refresh { inspector.peers.rows.count == 1 }
        #expect(inspector.peers.rows.first.map { PeerColumn.sourceText($0.value) } == "Added by you")

        // Asked first, and then for good.
        inspector.askToBan(inspector.peers.ids)
        let ban = try #require(inspector.peerBan)
        #expect(await app.model.queue.bannedPeers().isEmpty)
        await inspector.confirmBan(ban)
        #expect(inspector.peers.rows.isEmpty && inspector.peerBan == nil && app.model.alert == nil)
        let banned = await app.model.queue.bannedPeers().map(\.address)
        #expect(banned.count == 1)
        #expect(await inspector.addPeer(entry) == false && inspector.peerProblem?.contains("Banned Peers") == true)

        await TorrentSettingsModel(app: app.model).unban(Set(banned))
        #expect(await inspector.addPeer(entry))
        try await refresh { inspector.peers.rows.count == 1 }

        app.model.perform(.pause, on: [id])
        await app.waitFor(.paused, id)
        await inspector.refresh()
        #expect(inspector.addPeerRefusal == PeerCommandError.notActive.message)
        await seeder.client.shutDown()
        await app.quit()
        #expect(app.blocked.isEmpty)
    }

    @Test func aPrivateTorrentTakesNoPeersFromTheOwner() {
        let fixture = Fixture()
        var job = fixture.job("secret", .running)
        job.kind = .torrent
        job.torrent = TorrentState(infoHash: String(repeating: "c3", count: 20), pieceLength: 100, pieceCount: 10, isPrivate: true)
        fixture.show([job])
        fixture.model.selection = [job.id]
        let inspector = InspectorModel(app: fixture.model)
        inspector.show(job.id)
        #expect(inspector.addPeerRefusal == PeerCommandError.isPrivate.message)
    }
}
