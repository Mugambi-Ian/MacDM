import Foundation
import MacDMModels
import MacDMTestSupport
import Testing
@testable import MacDMTorrent

// Totals of all torrents (spec/13 section 20.17). T68.

@Suite(.serialized) struct StatisticsTests {
    @Test func T68_totalsAddUpAcrossARestartAndReset() async throws {
        let fixtures = [TorrentFixture.single("a.bin", size: 2 * mebibyte + 5, seed: 1, trackers: [["http://127.0.0.1:9/a"]]),
                        TorrentFixture.single("b.bin", size: mebibyte, seed: 2, trackers: [["http://127.0.0.1:9/a"]])]
        let total = fixtures.reduce(0) { $0 + $1.totalLength }
        let seeder = try TestClient { _ in } environment: { $0.tracker = FakeTracker.peers { [] } }
        for fixture in fixtures { try await seeder.seed(fixture) }
        let port = try #require(seeder.client.portStatus.listening)
        let place = try TemporaryDirectory()
        func client() throws -> TestClient { try TestClient(folder: place) { _ in } environment: { $0.tracker = FakeTracker.peers { [port] } } }

        let first = try client()
        await first.client.countAdded(1)
        await EventLog(first.client.start(try await first.job(fixtures[0]), resume: false)).finish()
        var seen = await first.client.torrentStatistics()
        #expect(seen.session == seen.allTime)
        #expect(seen.session.downloadedBytes == fixtures[0].totalLength && seen.session.completed == 1 && seen.session.added == 1)
        #expect(seen.session.activeSeconds > 0 && seen.session.ratio == 0)
        await first.client.shutDown()

        let second = try client()
        seen = await second.client.torrentStatistics()
        #expect(seen.session.downloadedBytes == 0 && seen.session.ratio == nil && seen.allTime.downloadedBytes == fixtures[0].totalLength)
        await second.client.countAdded(1)
        await EventLog(second.client.start(try await second.job(fixtures[1]), resume: false)).finish()
        seen = await second.client.torrentStatistics()
        #expect(seen.session.downloadedBytes == fixtures[1].totalLength && seen.allTime.downloadedBytes == total)
        #expect(seen.allTime.completed == 2 && seen.allTime.added == 2)

        // The other side of it. The last blocks may just have been handed on.
        await eventually { await seeder.client.torrentStatistics().allTime.uploadedBytes == total }
        #expect(await seeder.client.torrentStatistics().allTime.completed == 0)

        // Its time counts until it has said goodbye to the trackers.
        await eventually { second.client.activeIDs.isEmpty }
        await second.client.resetTorrentStatistics()
        #expect(await second.client.torrentStatistics().allTime == .init())
        await second.client.shutDown()
        let third = try client()
        #expect(await third.client.torrentStatistics().allTime == .init())
        await third.client.shutDown()
        await seeder.client.shutDown()
    }

    @Test func activeTimeIsCountedOnceForAllAndTheFileOnceAMinute() async throws {
        let folder = try TemporaryDirectory()
        let clock = ManualClock()
        let keeper = StatisticsKeeper(paths: folder.paths, time: .make(clock), now: { .now })
        let file = folder.paths.dataDirectory.appending(path: "torrent-stats.json")
        _ = await keeper.current()
        #expect(clock.sleeperCount == 0)
        keeper.torrentStarted()
        await clock.advance(by: .seconds(10))
        keeper.torrentStarted()
        await clock.advance(by: .seconds(10))
        keeper.torrentStopped()
        await clock.advance(by: .seconds(10))
        keeper.torrentStopped()
        await clock.advance(by: .seconds(10))
        #expect(await keeper.current().session.activeSeconds == 30)
        for _ in 0..<1_000 { keeper.uploaded(3) }
        await eventually { clock.sleeperCount == 1 }
        await eventually {
            await clock.advance(by: .seconds(10))
            return FileManager.default.fileExists(atPath: file.path(percentEncoded: false))
        }
        #expect(await StatisticsKeeper(paths: folder.paths, time: .make(clock), now: { .now }).current().allTime.uploadedBytes == 3_000)
    }

    @Test func aDamagedOrHostileFileDoesNoHarm() async throws {
        for text in ["", "{", #"{"version":1,"since":0,"totals":{"downloadedBytes":9223372036854775807,"uploadedBytes":-5,"activeSeconds":-1,"added":9223372036854775807,"completed":-9}}"#] {
            let folder = try TemporaryDirectory()
            try FileManager.default.createDirectory(at: folder.paths.dataDirectory, withIntermediateDirectories: true)
            try Data(text.utf8).write(to: folder.paths.dataDirectory.appending(path: "torrent-stats.json"))
            let keeper = StatisticsKeeper(paths: folder.paths, time: .make(ContinuousClock()), now: { .now })
            _ = await keeper.current()
            keeper.downloaded(1)
            keeper.added(1)
            let totals = await keeper.current().allTime
            #expect(totals.downloadedBytes == (text.count > 9 ? .max : 1) && totals.uploadedBytes == 0 && totals.activeSeconds == 0 && totals.completed == 0)
        }
    }
}
