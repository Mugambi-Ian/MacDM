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
}
