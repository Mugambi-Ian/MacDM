import Foundation
import MacDMModels
import MacDMTestSupport
import MacDMTorrent
import Testing
@testable import MacDM

/// What later torrent work added, through the whole app below its windows. Everything is on this Mac.
@MainActor
@Suite(.serialized)
struct TorrentFollowUpTests {
    /// Nobody to download from but a web server, which the app has to be wired up to use.
    @Test func aTorrentWithOnlyAWebSeedCompletes() async throws {
        let server = try await RangeServer.start()
        let size: Int64 = 1_500_000
        let fixture = TorrentFixture.single("only web.bin", size: size, seed: 5).with([
            "url-list": TorrentFixture.list([server.url("other name.bin", size: size, seed: 5).absoluteString])])
        let app = try LiveApp()
        await app.launchForTorrents { $0.torrentSeedPolicy = .stopWhenComplete }
        let id = try await app.add(JobDraft(url: try app.torrentFile(fixture), origin: .manual))
        await app.waitFor(.completed, id)
        let job = try #require(app.job(id))
        #expect(job.lastError == nil && job.torrent?.downloadedBytes == size)
        #expect(fixture.isComplete(at: URL(filePath: try #require(job.finalPath))))
        #expect(try server.requests().contains { $0.range != nil })
        await app.quit()
        #expect(app.blocked.isEmpty)
    }

    /// Two trackers on this Mac; one is taken off the list while the torrent runs.
    @Test func aRunningTorrentTakesAChangedTrackerList() async throws {
        let first = try await TorrentTracker.start(), second = try await TorrentTracker.start()
        let fixture = TorrentFixture.single("one.bin", size: 300_000, trackers: [[first.httpURL], [second.httpURL]])
        let app = try LiveApp()
        await app.launchForTorrents()
        let id = try await app.add(JobDraft(url: try app.torrentFile(fixture), origin: .manual))
        app.model.selection = [id]
        let inspector = InspectorModel(app: app.model)
        await app.wait { !first.announces().isEmpty && !second.announces().isEmpty }
        func row(tier: Int) -> String? { inspector.trackers.rows.first { $0.value.tier == tier && $0.value.state == .working }?.id }
        for _ in 0..<600 where row(tier: 1) == nil || row(tier: 2) == nil {
            await inspector.refresh()
            try await Task.sleep(for: .milliseconds(50))
        }
        let gone = try #require(row(tier: 1))
        await inspector.showAddresses([gone])
        #expect(inspector.shownAddresses == [gone: first.httpURL])

        await inspector.removeTrackers([gone])
        await app.wait { app.job(id)?.torrent?.trackers == [[second.httpURL]] }
        // The removed one is told goodbye, and only that one.
        await app.wait { first.announces().contains { $0.event == "stopped" } }
        #expect(!second.announces().contains { $0.event == "stopped" })
        await inspector.refresh()
        #expect(inspector.trackers.rows.count { $0.value.kind == .tracker } == 1)

        app.model.perform(.pause, on: [id])
        await app.waitFor(.paused, id)
        #expect(app.job(id)?.torrent?.trackers == [[second.httpURL]])
        let asked = first.announces().count
        app.model.perform(.resume, on: [id])
        await app.wait { second.announces().count { $0.event == "started" } == 2 }
        #expect(first.announces().count == asked && app.job(id)?.torrent?.trackers == [[second.httpURL]])
        await app.quit()
        #expect(app.blocked.isEmpty)
    }
}
