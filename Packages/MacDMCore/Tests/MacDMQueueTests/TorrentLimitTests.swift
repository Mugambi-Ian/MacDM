import Foundation
import MacDMModels
import MacDMTestSupport
import Testing

@testable import MacDMQueue

// T59: how many torrents are active, which of them count, and Force Start (spec/13 section 20.11).

private func seeds(_ numbers: ClosedRange<Int>) -> [Job] {
    numbers.map { number in
        Job(kind: .torrent, name: "t\(number)", sources: [Source(url: URL(filePath: "/nowhere/t.torrent"))],
            destinationDirectory: Rig.folder, finalPath: Rig.folder + "/t\(number)", status: .completed, queueIndex: number,
            torrent: torrent(number))
    }
}

@Test func T59_limitsAndForceStartWithEightTorrents() async throws {
    let h = try await Rig {
        $0.torrentMaxActiveDownloads = 3
        $0.torrentIgnoreSlow = false
        // Counts files only.
        $0.maxRunningJobs = 1
    }
    var ids: [Job.ID] = []
    for number in 1...8 { ids.append(await h.addTorrent(number)) }
    await h.expectTorrents(Array(ids.prefix(3)))
    #expect(await h.status(ids[3]) == .queued)
    let file = await h.add()[0]
    await h.expectActive([file])
    // Without the rule, time changes nothing.
    await h.advance(120)
    #expect(h.torrents.active == Set(ids.prefix(3)))

    // Two that take no place, beside the three that do.
    await h.queue.forceStart([ids[6], ids[7]])
    await h.expectTorrents(Array(ids.prefix(3)) + ids.suffix(2))
    #expect(await h.job(ids[7])?.torrent?.options.isForced == true)
    // Not forced any more, they run on, but nobody else starts until there is room.
    await h.queue.forceStart([ids[6], ids[7]], false)
    await h.queue.pause([ids[0]])
    await h.expectTorrents(Array(ids[1...2]) + ids.suffix(2))
    await settleTasks()
    #expect(await h.status(ids[3]) == .queued)
    await h.queue.pause([ids[6], ids[7]])
    await h.expectTorrents(Array(ids[1...3]))

    // Pausing ends it, and forcing starts what was paused.
    await h.queue.forceStart([ids[0]])
    await h.expectTorrents(Array(ids[0...3]))
    await h.queue.pause([ids[0]])
    #expect(await h.job(ids[0])?.torrent?.options.isForced == false)
    // Other limits take effect at once; 0 is none.
    await h.edit { $0.torrentMaxActiveDownloads = 0 }
    await h.expectTorrents(Array(ids[1...5]))
}

@Test func T59_slowTorrentsDoNotCount() async throws {
    let h = try await Rig { $0.torrentMaxActiveDownloads = 2 }
    var ids: [Job.ID] = []
    for number in 1...8 { ids.append(await h.addTorrent(number)) }
    await h.expectTorrents(Array(ids.prefix(2)))
    h.torrents.send(progress(ids[0], rate: 5_000), to: ids[0])
    h.torrents.send(progress(ids[1], rate: 1_000), to: ids[1])
    await eventually { await h.queue.latestProgress[ids[1]] != nil }
    await h.advance(59)
    #expect(h.torrents.active == Set(ids.prefix(2)))
    // The second one has been under 2 KiB/s for a minute: another starts.
    await h.advance(2)
    await h.expectTorrents(Array(ids.prefix(3)))
    #expect(await h.status(ids[3]) == .queued)
    // The third gets nothing either.
    await h.advance(61)
    await h.expectTorrents(Array(ids.prefix(4)))
    // Now both are fast. Nothing is stopped for that, and nothing new starts.
    for id in ids[1...3] { h.torrents.send(progress(id, rate: 50_000), to: id) }
    await eventually { await h.queue.latestProgress[ids[3]]?.bytesPerSecond == 50_000 }
    await h.advance(120)
    #expect(h.torrents.active == Set(ids.prefix(4)))
    await h.queue.pause([ids[0], ids[1]])
    await settleTasks()
    #expect(h.torrents.active == Set(ids[2...3]))
}

@Test func T59_downloadsComeBeforeSeedsWhenPlacesAreFew() async throws {
    let saved = seeds(1...6)
    let h = try await Rig(jobs: saved) {
        $0.torrentMaxActive = 4
        $0.torrentIgnoreSlow = false
    }
    await h.expectTorrents(saved.prefix(4).map(\.id))
    #expect(await h.activity(saved[4].id)?.isQueuedForSeeding == true)
    // Each download takes the place of the last seed in the list.
    let first = await h.addTorrent(11)
    let second = await h.addTorrent(12)
    await h.expectTorrents(saved.prefix(2).map(\.id) + [first, second])
    #expect(await h.activity(saved[2].id)?.isQueuedForSeeding == true)
    #expect(await h.status(saved[2].id) == .completed)
    // A forced seed keeps its place outside the limits.
    await h.queue.forceStart([saved[5].id])
    await h.expectTorrents(saved.prefix(2).map(\.id) + [saved[5].id, first, second])
    await h.queue.pause([first, second])
    await h.expectTorrents(saved.prefix(4).map(\.id) + [saved[5].id])
    // Stopping it ends that.
    await h.queue.setSeeding([saved[5].id], active: false)
    await h.expectTorrents(saved.prefix(4).map(\.id))
    #expect(await h.job(saved[5].id)?.torrent?.options.isForced == false)
}

@Test func theOptionsOfATorrentReachTheClient() async throws {
    let h = try await Rig()
    let id = await h.addTorrent()
    let options = TorrentOptions(uploadLimit: 5_000, maximumPeers: 12, inOrder: true, superSeeding: true)
    await h.queue.update(id, .torrentOptions(options))
    #expect(await h.job(id)?.torrent?.options == options)
    await eventually { h.torrents.state.withLock { $0.options.last?.1 } == options }
    // What the client says about them is old news, except that super-seeding is over.
    var state = try #require(await h.job(id)?.torrent)
    state.options = TorrentOptions()
    h.torrents.send(.metadata(state), to: id)
    await eventually { await h.job(id)?.torrent?.options.superSeeding == false }
    #expect(await h.job(id)?.torrent?.options.inOrder == true)
}
