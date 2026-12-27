import Foundation
import MacDMModels
import MacDMTestSupport
import Synchronization
import Testing

@testable import MacDMQueue

// T65: `.torrent` files that appear in a folder (spec/13 section 20.14).

private final class Problems: Sendable {
    let all = Mutex<[WatchFolderProblem]>([])
    var names: [String?] { all.withLock { $0.map(\.fileName) } }
    init(_ stream: AsyncStream<WatchFolderProblem>) {
        Task { for await problem in stream { all.withLock { $0.append(problem) } } }
    }
}

private func names(_ folder: URL) -> [String] { ((try? FileManager.default.contentsOfDirectory(atPath: folder.path(percentEncoded: false))) ?? []).sorted() }

private func script(_ h: Rig, _ text: String, _ number: Int) {
    h.torrents.state.withLock {
        $0.previews[text] = TorrentPreview(name: "t\(number)", sourceURL: URL(filePath: "/nowhere/\(number).torrent"), totalBytes: 100, state: torrent(number))
    }
}

extension Rig {
    /// Lets the folder take another look at files that have just changed, until `condition` holds.
    func look(until condition: @escaping @Sendable () async -> Bool, sourceLocation: SourceLocation = #_sourceLocation) async {
        await eventually(sourceLocation: sourceLocation) {
            await clock.advance(by: .milliseconds(500))
            return await condition()
        }
    }
}

@Test func T65_validFilesAreAddedAndMovedInvalidOnesStay() async throws {
    let folder = try TemporaryDirectory()
    let watched = folder.url.appending(path: "in", directoryHint: .isDirectory)
    try FileManager.default.createDirectory(at: watched, withIntermediateDirectories: true)
    let h = try await Rig()
    script(h, "one", 1)
    script(h, "two", 2)
    let problems = Problems(await h.queue.watchFolderProblems())
    try Data("one".utf8).write(to: watched.appending(path: "a.torrent"))
    try Data("rubbish".utf8).write(to: watched.appending(path: "bad.torrent"))
    try Data("one".utf8).write(to: watched.appending(path: "notes.txt"))
    try FileManager.default.createSymbolicLink(at: watched.appending(path: "link.torrent"), withDestinationURL: watched.appending(path: "a.torrent"))
    // Off by default.
    await h.advance(5)
    #expect(await h.queue.allJobs().isEmpty)

    // What is there when it is turned on.
    await h.edit { $0.torrentWatchFolder = watched.path(percentEncoded: false) }
    await h.look { names(watched) == ["Added", "bad.torrent", "link.torrent", "notes.txt"] && problems.names == ["bad.torrent"] }
    #expect(names(watched.appending(path: "Added")) == ["a.torrent"])
    let jobs = await h.queue.allJobs()
    #expect(jobs.map(\.name) == ["t1"] && jobs.first?.destinationDirectory == Rig.folder && jobs.first?.status == .running)

    // What comes later. The same torrent again is put away as well, under another name.
    try Data("two".utf8).write(to: watched.appending(path: "B.TORRENT"))
    try Data("one".utf8).write(to: watched.appending(path: "a.torrent"))
    await h.look { names(watched) == ["Added", "bad.torrent", "link.torrent", "notes.txt"] }
    #expect(names(watched.appending(path: "Added")) == ["B.TORRENT", "a (1).torrent", "a.torrent"])
    #expect(await h.queue.allJobs().count == 2)
    // Reported once, however often the folder changes.
    #expect(problems.names == ["bad.torrent"])
    // Until it is another file.
    try Data("more rubbish".utf8).write(to: watched.appending(path: "bad.torrent"))
    await h.look { problems.names == ["bad.torrent", "bad.torrent"] }

    // Deleted instead, if wanted.
    await h.edit { $0.torrentWatchFolderDeletes = true }
    script(h, "three", 3)
    try Data("three".utf8).write(to: watched.appending(path: "c.torrent"))
    await h.look { names(watched) == ["Added", "bad.torrent", "link.torrent", "notes.txt"] }
    #expect(names(watched.appending(path: "Added")).count == 3)
    #expect(await h.queue.allJobs().count == 3)
    await h.queue.shutDown()
}

@Test func T65_aFileThatIsStillWrittenIsLeftAlone() async throws {
    let folder = try TemporaryDirectory()
    let looked = Mutex<[String]>([])
    let clock = ManualClock()
    let problems = Mutex(0)
    let watch = WatchFolder(folder: folder.url.path(percentEncoded: false), deletes: true, clock: clock) { url in
        looked.withLock { $0.append(String(decoding: (try? Data(contentsOf: url)) ?? Data(), as: UTF8.self)) }
        return .added(UUID())
    } report: { _ in problems.withLock { $0 += 1 } }
    let file = folder.url.appending(path: "slow.torrent")
    try Data("a".utf8).write(to: file)
    await watch.start()
    for text in ["ab", "abc", "abcd"] {
        let handle = try FileHandle(forWritingTo: file)
        try handle.write(contentsOf: Data(text.utf8))
        try handle.close()
        await clock.advance(by: .seconds(1))
        await settleTasks()
        #expect(looked.withLock { $0 }.isEmpty)
    }
    await eventually {
        await clock.advance(by: .milliseconds(500))
        return looked.withLock { $0 } == ["abcd"]
    }
    // The folder goes away, and comes back.
    let moved = folder.url.appendingPathExtension("moved")
    try FileManager.default.moveItem(at: folder.url, to: moved)
    await eventually { problems.withLock { $0 } == 1 }
    try FileManager.default.moveItem(at: moved, to: folder.url)
    try Data("again".utf8).write(to: folder.url.appending(path: "x.torrent"))
    await eventually {
        await clock.advance(by: .seconds(1))
        return looked.withLock { $0 }.last == "again"
    }
    #expect(problems.withLock { $0 } == 1)
    await watch.stop()
}

/// The file that is added is the one that is deleted or put away, and it stays in the folder.
@Test(arguments: [true, false]) func aFileThatTakesThePlaceOfAnotherIsNotPutAwayUnseen(deletes: Bool) async throws {
    let folder = try TemporaryDirectory()
    let clock = ManualClock()
    let file = folder.url.appending(path: "a.torrent"), looked = Mutex<[String]>([])
    let watch = WatchFolder(folder: folder.url.path(percentEncoded: false), deletes: deletes, clock: clock) { url in
        let text = String(decoding: (try? Data(contentsOf: url)) ?? Data(), as: UTF8.self)
        looked.withLock { $0.append(text) }
        // Saved again meanwhile.
        if text == "one" { try? Data("two!".utf8).write(to: file) }
        return .added(UUID())
    } report: { _ in }
    try Data("one".utf8).write(to: file)
    await watch.start()
    await eventually {
        await clock.advance(by: .milliseconds(500))
        return !FileManager.default.fileExists(atPath: file.path(percentEncoded: false))
    }
    #expect(looked.withLock { $0 } == ["one", "two!"])
    await watch.stop()
}

@Test func filesAreNotPutAwayThroughALink() async throws {
    let folder = try TemporaryDirectory(), elsewhere = try TemporaryDirectory()
    let clock = ManualClock(), problems = Mutex(0)
    try FileManager.default.createSymbolicLink(at: folder.url.appending(path: "Added"), withDestinationURL: elsewhere.url)
    try Data("one".utf8).write(to: folder.url.appending(path: "a.torrent"))
    let watch = WatchFolder(folder: folder.url.path(percentEncoded: false), deletes: false, clock: clock) { _ in .added(UUID()) }
        report: { _ in problems.withLock { $0 += 1 } }
    await watch.start()
    await eventually {
        await clock.advance(by: .milliseconds(500))
        return problems.withLock { $0 } == 1
    }
    #expect(names(folder.url) == ["Added", "a.torrent"] && names(elsewhere.url).isEmpty)
    await watch.stop()
}
