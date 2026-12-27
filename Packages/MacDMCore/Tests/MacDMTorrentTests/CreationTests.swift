import Foundation
import MacDMModels
import MacDMTestSupport
import Synchronization
import Testing
@testable import MacDMTorrent

// Making torrents (spec/13 section 20.13). T64.

/// Sizes around the edges of blocks and pieces, names whose order depends on bytes, and things that must
/// be left out.
private let album = TorrentFixture.multiple("Al bum \u{e9}", [
    .init(["B.bin"], size: 200_001, seed: 1), .init(["a", "z.bin"], size: 65_536, seed: 2), .init(["a", "zz", "x"], size: 16_384, seed: 3),
    .init(["a.bin"], size: 65_537, seed: 4), .init(["a-b"], size: 1, seed: 5), .init(["empty"], size: 0),
    .init(["\u{fc}ber.txt"], size: 131_072, seed: 6), .init(["\u{1F600}"], size: 70_000, seed: 7), .init(["twin"], size: 200_001, seed: 1),
])

private func hex(_ data: Data) -> String { data.map { String(format: "%02x", $0) }.joined() }

@Suite(.serialized) struct CreationTests {
    @Test(arguments: TorrentMetaVersion.allCases, [16_384, 65_536, 1_048_576]) func T64_theSameBytesAsTheReference(_ version: TorrentMetaVersion, _ pieceLength: Int) async throws {
        let folder = try TemporaryDirectory()
        let root = try album.write(to: folder.url)
        for source in [root, root.appending(path: "B.bin")] {
            for isPrivate in [false, true] {
                let recipe = TorrentRecipe(source: source, version: version, pieceLength: Int64(pieceLength), isPrivate: isPrivate)
                let first = try await TorrentCreator.create(recipe, now: Date(timeIntervalSince1970: 1_000))
                let second = try await TorrentCreator.create(recipe, now: Date(timeIntervalSince1970: 9_000))
                let metainfo = try Metainfo(torrentFile: first.data)
                #expect(try Metainfo(torrentFile: second.data).infoHash == metainfo.infoHash && first.data != second.data)
                if version == .v1 {
                    let reference = try await Version1Reference.build(source, pieceLength: pieceLength, isPrivate: isPrivate)
                    #expect(hex(metainfo.rawInfo) == reference.info && first.state.infoHashV1 == reference.v1)
                } else {
                    let reference = try await Version2Reference.build(source, version == .v2 ? .v2 : .hybrid, pieceLength: pieceLength, isPrivate: isPrivate)
                    #expect(hex(metainfo.rawInfo) == reference.info)
                    #expect(first.state.infoHashV2 == reference.v2 && first.state.infoHashV1 == reference.v1)
                    let layers = metainfo.v2?.layers.map { ($0.key.hex, hex(Hash32.joined($0.value))) } ?? []
                    #expect(Dictionary(uniqueKeysWithValues: layers) == reference.layers)
                }
            }
        }
    }

    @Test(arguments: TorrentMetaVersion.allCases) func T64_aCreatedTorrentIsSeededAndDownloaded(_ version: TorrentMetaVersion) async throws {
        let seeder = try TestClient { _ in } environment: { $0.tracker = FakeTracker.peers { [] } }
        let root = try album.write(to: seeder.downloads)
        let created = try await seeder.client.createTorrent(TorrentRecipe(source: root, version: version, trackers: [["http://127.0.0.1:9/a"]])) { _ in }
        func job(_ client: TestClient) async throws -> Job {
            let preview = try await client.client.inspect(.file(created.data))
            return Job(kind: .torrent, name: preview.name, sources: [Source(url: preview.sourceURL)], destinationDirectory: client.downloads.path(percentEncoded: false),
                       totalBytes: preview.totalBytes, status: .running, torrent: preview.state)
        }
        var seeding = try await job(seeder)
        seeding.status = .completed
        seeding.finalPath = root.path(percentEncoded: false)
        seeding.torrent?.seedPolicy = .forever
        seeding.torrent?.options.skipsCheck = true
        _ = seeder.client.start(seeding, resume: true)
        await eventually { await seeder.client.torrentSnapshot(seeding.id)?.phase == .seeding }
        let port = try #require(seeder.client.portStatus.listening)
        let leecher = try TestClient { _ in } environment: { $0.tracker = FakeTracker.peers { [port] } }
        let log = EventLog(leecher.client.start(try await job(leecher), resume: false))
        let finished = try #require(await log.finish())
        #expect(album.matches(URL(filePath: finished.partPath)))
        await leecher.client.shutDown()
        await seeder.client.shutDown()
    }

    @Test func T64_everythingTheOwnerSaysIsInIt() async throws {
        let folder = try TemporaryDirectory()
        let root = try album.write(to: folder.url)
        for name in [".DS_Store", "._B.bin", "a/.DS_Store", ".hidden/file"] {
            let url = root.appending(path: name)
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data("x".utf8).write(to: url)
        }
        try FileManager.default.createSymbolicLink(at: root.appending(path: "link"), withDestinationURL: URL(filePath: "/etc/hosts"))
        var recipe = TorrentRecipe(source: root, trackers: TorrentRecipe.trackers("http://127.0.0.1:1/a\n udp://127.0.0.1:2 \n\n\nhttps://127.0.0.1:3/b\n"),
                                   webSeeds: ["http://127.0.0.1:4/files/"], isPrivate: true, comment: "Two\nlines", sourceTag: "TAG")
        let created = try await TorrentCreator.create(recipe, now: Date(timeIntervalSince1970: 1_000))
        let metainfo = try Metainfo(torrentFile: created.data)
        #expect(created.state.trackers == [["http://127.0.0.1:1/a", "udp://127.0.0.1:2"], ["https://127.0.0.1:3/b"]])
        #expect(created.state.webSeeds == ["http://127.0.0.1:4/files/"] && created.state.isPrivate && metainfo.isHybrid)
        #expect(created.state.comment == "Two\nlines" && created.state.creator == "MacDM" && created.state.creationDate == Date(timeIntervalSince1970: 1_000))
        #expect(created.state.files.count == album.files.count)
        #expect(created.state.files.allSatisfy { file in !file.path.contains { $0.hasPrefix(".") || $0 == "link" } })
        let link = try MagnetLink(created.magnet)
        #expect(link.infoHash == metainfo.infoHash && link.displayName == album.name && link.trackers.count == 3)
        // The tag makes it another torrent.
        recipe.sourceTag = ""
        #expect(try await TorrentCreator.create(recipe).state.infoHashV1 != created.state.infoHashV1)
        recipe.includesHiddenFiles = true
        #expect(try await TorrentCreator.create(recipe).state.files.count == album.files.count + 4)
    }

    @Test func whatCannotBecomeATorrentIsRefused() async throws {
        let folder = try TemporaryDirectory()
        func expect(_ error: TorrentCreationError, _ recipe: TorrentRecipe) async {
            await #expect(throws: error) { try await TorrentCreator.create(recipe) }
        }
        let empty = folder.url.appending(path: "empty")
        try FileManager.default.createDirectory(at: empty, withIntermediateDirectories: true)
        await expect(.empty, TorrentRecipe(source: empty))
        await expect(.sourceMissing, TorrentRecipe(source: folder.url.appending(path: "none")))
        let file = folder.url.appending(path: "file")
        try Data("x".utf8).write(to: file)
        await expect(.invalidPieceLength, TorrentRecipe(source: file, pieceLength: 65_537))
        await expect(.invalidPieceLength, TorrentRecipe(source: file, pieceLength: 32 << 20))
        await expect(.invalidTracker, TorrentRecipe(source: file, trackers: [["ftp://127.0.0.1/"]]))
        await expect(.invalidWebSeed, TorrentRecipe(source: file, webSeeds: ["nonsense"]))
        // Shown as a slash by the Finder, and changed by every client that reads the torrent.
        try Data("x".utf8).write(to: empty.appending(path: "a:b"))
        await expect(.invalidName("a:b"), TorrentRecipe(source: empty))
    }

    @Test func pieceSizesAreChosenForAThousandToTwoThousandPieces() {
        for total: Int64 in [1, 16_384 * 2_000, 16_384 * 2_000 + 1, 700 << 20, 4 << 30, 33 << 30, 1 << 40] {
            let length = TorrentRecipe.automaticPieceLength(total)
            let pieces = (total + length - 1) / length
            #expect(TorrentRecipe.pieceLengths.contains(length))
            #expect(length == TorrentRecipe.largestPiece || pieces <= 2_000)
            #expect(length == TorrentRecipe.smallestPiece || pieces >= 1_000)
        }
    }

    @Test func creationIsCancelledAndReportsProgress() async throws {
        let folder = try TemporaryDirectory()
        let source = folder.url.appending(path: "sparse.bin")
        #expect(FileManager.default.createFile(atPath: source.path(percentEncoded: false), contents: nil))
        // Takes no space.
        let handle = try FileHandle(forWritingTo: source)
        try handle.truncate(atOffset: 4 << 30)
        try handle.close()
        let seen = Mutex<[Double]>([])
        let started = AsyncStream<Void>.makeStream()
        let task = Task {
            try await TorrentCreator.create(TorrentRecipe(source: source)) { fraction in
                seen.withLock { $0.append(fraction) }
                started.continuation.yield()
            }
        }
        for await _ in started.stream { break }
        task.cancel()
        await #expect(throws: CancellationError.self) { try await task.value }
        #expect(seen.withLock { $0.last ?? 1 } < 1)

        try Data(repeating: 7, count: 3_000_000).write(to: source)
        seen.withLock { $0 = [] }
        _ = try await TorrentCreator.create(TorrentRecipe(source: source)) { fraction in seen.withLock { $0.append(fraction) } }
        #expect(seen.withLock { $0.max() } == 1 && seen.withLock { $0.count } <= 101)
    }
}
