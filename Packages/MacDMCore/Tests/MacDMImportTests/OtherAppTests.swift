import Foundation
@testable import MacDMImport
import MacDMModels
import MacDMTestSupport
import MacDMTorrent
import Synchronization
import Testing

private typealias Fixture = OtherAppFixture
private let path = OtherAppFixture.path

/// Where an import is when the app dies just before the list has the new downloads: it never goes on.
private actor DyingInserter: JobInserting {
    private(set) var jobs: [Job]?
    func insert(_ jobs: [Job]) async {
        self.jobs = jobs
        try? await Task.sleep(for: .seconds(3_600))
    }
}

private struct Harness {
    let fixture: OtherAppFixture
    let inserter: RecordingInserter
    let importer: OtherAppImporter
    let dying = DyingInserter()

    /// `dies`: at the moment the downloads are added. `saves`: the list is on the disk after an import.
    init(_ fixture: OtherAppFixture, existing: [Job] = [], limit: Int = OtherAppImporter.importLimit, dies: Bool = false, saves: Bool = false,
         hooks change: (inout ImportHooks) -> Void = { _ in }) {
        self.fixture = fixture
        let inserter = RecordingInserter(existing)
        self.inserter = inserter
        var hooks = ImportHooks()
        // What the tests have just written is at rest (see `AriaReader.recordInterval`).
        hooks.now = { Date.now.addingTimeInterval(3_600) }
        change(&hooks)
        let downloads = path(fixture.paths.defaultDownloadDirectory)
        importer = OtherAppImporter(environment: OtherAppEnvironment(
            homeDirectory: fixture.home, paths: fixture.paths, existingJobs: { await inserter.jobs }, inserter: dies ? dying : inserter,
            downloadDirectory: { downloads }, saveList: { saves }), hooks: hooks, importLimit: limit)
    }

    /// Imports until the app dies, and returns what it was about to add.
    func importUntilItDies() async throws -> (jobs: [Job], work: Task<OtherAppImportSummary, any Error>) {
        let work = Task { try await importAll() }
        for _ in 0..<4_000 {
            if let jobs = await dying.jobs { return (jobs, work) }
            try await Task.sleep(for: .milliseconds(5))
        }
        work.cancel()
        throw TestFailure(description: "the import never came to add its downloads")
    }

    var journals: [ImportJournal] { ImportJournal.leftBehind(fixture.paths) }
    var copies: [String] {
        (FileManager.default.enumerator(atPath: path(fixture.media))?.compactMap { $0 as? String } ?? []).filter { $0.hasSuffix(".macdmpart") }.sorted()
    }

    func importAll() async throws -> OtherAppImportSummary { try await importer.importDownloads(from: Set(OtherApp.allCases)) }
    func only() async throws -> OtherAppScan.Found { try #require(try await importer.scan().apps.first) }
    func job() async throws -> Job { try #require(await inserter.jobs.first) }

    /// What is in MacDM's folder of torrents.
    var saved: [String] {
        ((try? FileManager.default.contentsOfDirectory(atPath: path(fixture.paths.torrentsDirectory))) ?? []).sorted()
    }

    /// Runs the real client on a job, without a network, until it has looked at the files.
    func check(_ job: Job, sourceLocation: SourceLocation = #_sourceLocation) async throws -> Int64 {
        var settings = Settings(paths: fixture.paths)
        settings.torrentPort = 0
        settings.torrentDHTEnabled = false
        settings.torrentUTPEnabled = false
        let client = TorrentClient(environment: TorrentEnvironment(paths: fixture.paths, settings: { [settings] in settings }, network: .loopback(allowsHost: { _ in false })))
        var job = job
        if job.status == .completed { job.torrent?.seeding = .notStarted } else { job.status = .running }
        let events = client.start(job, resume: true)
        // Complete torrents are finished at once and leave the client.
        let finish = Task {
            for await event in events {
                if case .finished = event { return true }
                if case .failed(let error, _) = event { Issue.record("\(error)", sourceLocation: sourceLocation) }
            }
            return false
        }
        var received: Int64 = -1
        for _ in 0..<12_000 {
            if let now = await client.torrentSnapshot(job.id), now.phase == .downloading || now.phase == .seeding {
                received = now.files.reduce(0) { $0 + $1.received }
                break
            }
            if await client.torrentSnapshot(job.id) == nil { break }
            try await Task.sleep(for: .milliseconds(5))
        }
        await client.shutDown()
        if await finish.value { received = job.torrent?.wantedBytes ?? 0 }
        return received
    }
}

private let piece = 256 * 1024

@Suite struct OtherAppTests {
    let fixture: OtherAppFixture
    init() throws { fixture = try OtherAppFixture() }

    private var single: TorrentFixture { .single("disk image.iso", size: 5 * Int64(piece) + 1_000, trackers: [["http://127.0.0.1:1/announce"]]) }
    private var folder: TorrentFixture {
        .multiple("Album", [.init(["a.bin"], size: 2 * Int64(piece), seed: 1), .init(["sub", "b.bin"], size: Int64(piece) + 5, seed: 2),
                            .init(["c.bin"], size: 2 * Int64(piece), seed: 3)], trackers: [["http://127.0.0.1:1/announce"]])
    }

    // MARK: Finding

    @Test func nothingIsFoundInAnEmptyHome() async throws {
        let h = Harness(fixture)
        for app in OtherApp.allCases { try FileManager.default.createDirectory(at: fixture.home.appending(path: app.folder), withIntermediateDirectories: true) }
        #expect(h.importer.apps().isEmpty)
        #expect(try await h.importer.scan() == OtherAppScan())
        #expect(try await h.importAll() == OtherAppImportSummary())
    }

    // MARK: Transmission

    @Test func aCompleteTorrentOfTransmissionStaysWhereItIs() async throws {
        try folder.write(to: fixture.media)
        try fixture.addTransmission(folder, ["destination": .string(path(fixture.media)), "progress": .object(["blocks": .string("all")]),
                                             "added-date": .integer(1_600_000_000), "done-date": .integer(1_600_000_100), "uploaded": .integer(77), "paused": .integer(0)])
        let before = try fixture.fingerprints()
        let h = Harness(fixture)
        #expect(try await h.only() == OtherAppScan.Found(app: .transmission, counts: [.finishedTorrent: 1]))
        #expect(h.saved.isEmpty)
        #expect(try await h.importAll() == OtherAppImportSummary(imported: [.finishedTorrent: 1]))
        let job = try await h.job()
        #expect(job.status == .completed && job.finalPath == path(fixture.media) + "/Album" && job.destinationDirectory == path(fixture.media))
        #expect(job.torrent?.seeding == .stopped(.byOwner) && job.origin == .otherApp(name: "Transmission") && job.torrent?.uploadedBytes == 77)
        #expect(job.createdAt == Date(timeIntervalSince1970: 1_600_000_000) && job.completedAt == Date(timeIntervalSince1970: 1_600_000_100))
        #expect(h.saved == ["\(folder.infoHashHex).torrent"])
        #expect(try await h.check(job) == folder.totalLength)
        try fixture.expectUnchanged(before)

        // Again: nothing twice.
        #expect(try await h.importAll() == OtherAppImportSummary(leftOut: [.alreadyInMacDM: 1]))
        #expect(await h.inserter.jobs.count == 1)
    }

    @Test func anUnfinishedTorrentIsClonedAndChecked() async throws {
        // Three pieces of six, one of them wrong.
        try fixture.writePart(single, bytes: 3 * Int64(piece), to: "disk image.iso.part")
        let file = fixture.media.appending(path: "disk image.iso.part")
        let handle = try FileHandle(forWritingTo: file)
        try handle.seek(toOffset: UInt64(piece) + 3)
        try handle.write(contentsOf: Data([1, 2, 3, 4]))
        try handle.close()
        try FileManager.default.setAttributes([.posixPermissions: 0o444], ofItemAtPath: path(file))
        try fixture.addTransmission(single, ["destination": .string("/nonexistent/there"), "incomplete_dir": .string(path(fixture.media)),
                                             "progress": .object(["blocks": .bytes(Data([0xFF, 0xFF, 0]))])])
        // Its final folder is on a disk that is not here.
        #expect(try await Harness(fixture).importAll().notContinued == ["Its folder is not there": 1])

        try fixture.addTransmission(single, ["destination": .string(path(fixture.media)), "progress": .object(["blocks": .bytes(Data([0xFF, 0xFF, 0]))])])
        let before = try fixture.fingerprints()
        let h = Harness(fixture)
        #expect(try await h.importAll() == OtherAppImportSummary(imported: [.unfinishedTorrent: 1], continued: 1))
        let job = try await h.job()
        #expect(job.status == .paused && job.receivedBytes == 0 && job.torrent?.path == path(fixture.media) + "/disk image.iso.macdmpart")
        #expect(try await h.check(job) == 2 * Int64(piece))
        try fixture.expectUnchanged(before)
    }

    @Test func filesNobodyWantsAreNotAskedFor() async throws {
        try folder.write(to: fixture.media)
        try FileManager.default.removeItem(at: fixture.media.appending(path: "Album/c.bin"))
        // Blocks of the first two files; the third is not wanted.
        try fixture.addTransmission(folder, ["destination": .string(path(fixture.media)), "dnd": .list([.integer(0), .integer(0), .integer(1)]),
                                             "priority": .list([.integer(1), .integer(-9), .integer(0)]),
                                             "progress": .object(["blocks": .bytes(Data(repeating: 0xFF, count: 6) + Data([0x80]) + Data(count: 4))])])
        let h = Harness(fixture)
        #expect(try await h.importAll().imported == [.finishedTorrent: 1])
        let job = try await h.job()
        #expect(job.torrent?.files.map(\.wanted) == [true, true, false] && job.torrent?.files.map(\.priority) == [1, -1, 0])
        #expect(job.totalBytes == 3 * Int64(piece) + 5)
    }

    @Test func renamedTorrentsAreFoundUnderTheirNewNames() async throws {
        try folder.write(to: fixture.media)
        try FileManager.default.moveItem(at: fixture.media.appending(path: "Album"), to: fixture.media.appending(path: "Other"))
        try fixture.addTransmission(folder, ["destination": .string(path(fixture.media)), "progress": .object(["blocks": .string("all")]),
                                             "files": .list(["Other/a.bin", "Other/sub/b.bin", "Other/c.bin"].map(Bencode.string))])
        let h = Harness(fixture)
        #expect(try await h.importAll().imported == [.finishedTorrent: 1])
        let job = try await h.job()
        #expect(job.finalPath == path(fixture.media) + "/Other" && job.name == "Other" && job.explicitName)
        #expect(try await h.check(job) == folder.totalLength)
    }

    @Test func magnetLinksOfTransmission() async throws {
        let hash = String(repeating: "ab", count: 20)
        try fixture.write(Data("magnet:?xt=urn:btih:\(hash)&dn=New".utf8), Fixture.transmission + "Torrents/\(hash).magnet")
        let old = Bencode.object(["magnet-info": .object(["info_hash": .bytes(Data(repeating: 0xCD, count: 20)), "display-name": .string("Old & new")]),
                                  "announce": .string("udp://127.0.0.1:1/announce")])
        try fixture.write(old.encoded(), Fixture.transmission + "Torrents/old.torrent")
        let h = Harness(fixture)
        #expect(try await h.importAll().imported == [.unfinishedTorrent: 2])
        let jobs = await h.inserter.jobs
        #expect(Set(jobs.map(\.name)) == ["New", "Old & new"] && jobs.allSatisfy { $0.status == .paused && $0.torrent?.metadataComplete == false })
        #expect(jobs.first { $0.name == "Old & new" }?.torrent?.trackers == [["udp://127.0.0.1:1/announce"]])
        #expect(jobs.allSatisfy { $0.primaryURL.map(TorrentLink.isMagnet) == true })
    }

    // MARK: qBittorrent

    @Test func qBittorrentKeepsTheTrackersInItsResumeFile() async throws {
        try single.write(to: fixture.media)
        try fixture.addQBittorrent(single, Fixture.resume(single, at: fixture.media, [
            "qBt-savePath": .string(path(fixture.media)), "trackers": .list([.list([.string("https://tracker.example/k3y")])]),
            "url-list": .list([.string("https://seed.example/f")]), "completed_time": .integer(1_700_000_500)]))
        let h = Harness(fixture)
        #expect(try await h.only().counts == [.finishedTorrent: 1])
        _ = try await h.importAll()
        let job = try await h.job()
        #expect(job.finalPath == path(fixture.media) + "/disk image.iso" && job.torrent?.uploadedBytes == 4_096)
        #expect(job.torrent?.trackers == [["https://tracker.example/k3y"]] && job.torrent?.webSeeds == ["https://seed.example/f"])
        #expect(job.completedAt == Date(timeIntervalSince1970: 1_700_000_500))
    }

    @Test func aTorrentWithoutItsOwnFolderIsClonedIntoOne() async throws {
        // "Don't create subfolder": the files lie in the folder with everything else.
        let all = try folder.write(to: fixture.media)
        for name in ["a.bin", "sub", "c.bin"] { try FileManager.default.moveItem(at: all.appending(path: name), to: fixture.media.appending(path: name)) }
        try FileManager.default.removeItem(at: all)
        try fixture.addQBittorrent(folder, Fixture.resume(folder, at: fixture.media, ["mapped_files": .list(["a.bin", "sub/b.bin", "c.bin"].map(Bencode.string))]))
        let before = try fixture.fingerprints()
        let h = Harness(fixture)
        #expect(try await h.importAll() == OtherAppImportSummary(imported: [.unfinishedTorrent: 1], continued: 1))
        let job = try await h.job()
        #expect(job.finalPath == nil && job.torrent?.path == path(fixture.media) + "/Album.macdmpart")
        #expect(try await h.check(job) == folder.totalLength)
        try fixture.expectUnchanged(before)
    }

    @Test func unfinishedFilesInAnotherFolderContinueInTheFinalOne() async throws {
        let temporary = fixture.media.appending(path: "temp")
        try fixture.writePart(folder, 0, bytes: 2 * Int64(piece), to: "temp/Album/a.bin")
        try fixture.writePart(folder, 1, bytes: 10, to: "temp/Album/sub/b.bin.!qB")
        try fixture.addQBittorrent(folder, Fixture.resume(folder, at: temporary, pieces: [0, 1], [
            "qBt-savePath": .string(path(fixture.media) + "/done"), "qBt-downloadPath": .string(path(temporary)),
            "file_priority": .list([.integer(4), .integer(7), .integer(0)])]))
        let h = Harness(fixture)
        #expect(try await h.importAll().continued == 1)
        let job = try await h.job()
        #expect(job.destinationDirectory == path(fixture.media) + "/done" && job.torrent?.files.map(\.wanted) == [true, true, false])
        #expect(job.torrent?.files.map(\.priority) == [0, 1, 0])
        #expect(try await h.check(job) == 2 * Int64(piece))
    }

    @Test func qBittorrentWithoutMetadataOrFiles() async throws {
        let hash = Data(repeating: 0x5A, count: 20)
        try fixture.write(Bencode.object(["info-hash": .bytes(hash), "name": .string("Waiting"), "trackers": .list([.list([.string("udp://127.0.0.1:9")])])]).encoded(),
                          Fixture.qBittorrent + "BT_backup/a.fastresume")
        try fixture.write(Bencode.object(["name": .string("No hash")]).encoded(), Fixture.qBittorrent + "BT_backup/b.fastresume")
        try fixture.write(Data("d4:name999999999:x".utf8), Fixture.qBittorrent + "BT_backup/c.fastresume")
        let h = Harness(fixture)
        #expect(try await h.only() == OtherAppScan.Found(app: .qBittorrent, counts: [.unfinishedTorrent: 1], leftOut: [.noTorrent: 1, .unusable: 1]))
        _ = try await h.importAll()
        #expect(try await h.job().name == "Waiting")
    }

    @Test func aDatabaseOfQBittorrentIsNotRead() async throws {
        try fixture.write(Data("SQLite format 3\0".utf8), Fixture.qBittorrent + "torrents.db")
        let h = Harness(fixture)
        #expect(try await h.only().problem == .database)
        #expect(try await h.importAll().failures == [.qBittorrent: .database])
    }

    // MARK: Deluge

    @Test func delugeIsReadFromItsResumeFileAlone() async throws {
        try single.write(to: fixture.media)
        try fixture.addDeluge([(single, Fixture.resume(single, at: fixture.media)), (folder, Fixture.resume(folder, at: fixture.media, pieces: []))])
        // A pickle that would do harm if it were run, and is not even opened.
        let pickle = try fixture.write(Data("cos\nsystem\n(S'false'\ntR.".utf8), ".config/deluge/state/torrents.state")
        try FileManager.default.setAttributes([.posixPermissions: 0], ofItemAtPath: path(pickle))
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: path(pickle)) }
        let h = Harness(fixture)
        #expect(try await h.importAll() == OtherAppImportSummary(imported: [.finishedTorrent: 1, .unfinishedTorrent: 1]))

        // The backup is used when the file itself is damaged.
        let state = fixture.home.appending(path: ".config/deluge/state")
        try FileManager.default.copyItem(at: state.appending(path: "torrents.fastresume"), to: state.appending(path: "torrents.fastresume.bak"))
        try fixture.write(Data("d3:abc".utf8), ".config/deluge/state/torrents.fastresume")
        #expect(try await Harness(fixture).only().counts == [.finishedTorrent: 1, .unfinishedTorrent: 1])
        try fixture.write(Data("garbage".utf8), ".config/deluge/state/torrents.fastresume.bak")
        #expect(try await Harness(fixture).only().problem == .damaged)
    }

    @Test func namesInDelugesFileCannotLeaveItsFolder() async throws {
        let entry = Bencode.bytes(Bencode.object(Fixture.resume(single, at: fixture.media)).encoded())
        try fixture.write(Bencode.object(["../../../secret": entry, "": entry, "zz": entry]).encoded(), ".config/deluge/state/torrents.fastresume")
        #expect(try await Harness(fixture).only() == OtherAppScan.Found(app: .deluge, leftOut: [.unusable: 3]))
    }

    // MARK: aria2 and Motrix

    private func aria(_ session: String, _ settings: String = "save-session=${HOME}/.aria2/list.txt\nrpc-secret=never\n") throws {
        try fixture.write(Data(settings.utf8), ".aria2/aria2.conf")
        try fixture.write(Data(session.utf8), ".aria2/list.txt")
    }

    @Test func linksOfAria2() async throws {
        let media = path(fixture.media)
        for name in ["done.zip", "going.zip", "stopped.zip"] { try Data(count: 500).write(to: fixture.media.appending(path: name)) }
        try Data("control".utf8).write(to: fixture.media.appending(path: "going.zip.aria2"))
        try aria("""
            # A comment
            https://a.example/x/done%2Ezip\thttps://b.example/done.zip\t
             gid=0123456789abcdef
             dir=\(media)
             checksum=sha-256=\(String(repeating: "A", count: 64))
            https://name:secret@a.example/going.zip
             dir=\(media)
             referer=*
             user-agent=Test/1
             header=Cookie: secret
             http-passwd=secret
            https://a.example/stopped.zip
             pause=true
             dir=\(media)
            https://a.example/list?id=4
             out=sub/named.bin
             dir=\(media)
            ftp://a.example/file
             dir=\(media)
            file.torrent
             dir=\(media)

            """)
        let before = try fixture.fingerprints()
        let h = Harness(fixture)
        #expect(try await h.only() == OtherAppScan.Found(app: .aria2, counts: [.finished: 1, .unfinished: 3], leftOut: [.unsupportedLink: 1, .noTorrent: 1]))
        #expect(try await h.importAll().total == 4)
        let jobs = await h.inserter.jobs
        func job(_ name: String) throws -> Job { try #require(jobs.first { $0.name == name }) }
        let done = try job("done.zip")
        #expect(done.status == .completed && done.finalPath == media + "/done.zip" && done.totalBytes == 500 && done.sources.count == 2)
        #expect(done.expectedSHA256 == String(repeating: "a", count: 64))
        let going = try job("going.zip")
        #expect(going.status == .paused && going.receivedBytes == 0 && going.primaryURL?.absoluteString == "https://a.example/going.zip")
        #expect(going.request.userAgent == "Test/1" && going.request.referer == going.primaryURL && going.request.headers.isEmpty)
        #expect(try job("stopped.zip").status == .paused)
        #expect(try job("named.bin").destinationDirectory == media + "/sub")
        #expect(try !String(decoding: JSONEncoder().encode(jobs), as: UTF8.self).contains("secret"))
        try fixture.expectUnchanged(before)
        #expect(try await h.importAll().leftOut[.alreadyInMacDM] == 4)
    }

    /// aria2 can make a file in its whole size before it writes its own record of it, and writes that
    /// record at most every ten minutes. So long a file with no record is not known to be finished.
    @Test func aFileThatAria2MayStillBeMakingIsNotFinished() async throws {
        let media = path(fixture.media)
        try Data(count: 500).write(to: fixture.media.appending(path: "fresh.zip"))
        try aria("https://a.example/fresh.zip\n dir=\(media)\n")
        let now = Date.now
        #expect(try await Harness(fixture) { $0.now = { now } }.only().counts == [.unfinished: 1])
        #expect(try await Harness(fixture) { $0.now = { now.addingTimeInterval(599) } }.only().counts == [.unfinished: 1])
        // A clock that was set back says nothing either.
        #expect(try await Harness(fixture) { $0.now = { now.addingTimeInterval(-3_600) } }.only().counts == [.unfinished: 1])
        let h = Harness(fixture) { $0.now = { now.addingTimeInterval(700) } }
        #expect(try await h.only().counts == [.finished: 1])
        let early = Harness(fixture) { $0.now = { now } }
        #expect(try await early.importAll().imported == [.unfinished: 1])
        let job = try await early.job()
        #expect(job.status == .paused && job.finalPath == nil && job.receivedBytes == 0)
    }

    @Test func torrentsOfAria2ThatMayStillBeMadeAreChecked() async throws {
        try folder.write(to: fixture.media)
        let file = try fixture.write(folder.metainfo, "torrents/a.torrent")
        try aria("\(path(file))\n dir=\(path(fixture.media))\n")
        let now = Date.now
        #expect(try await Harness(fixture) { $0.now = { now } }.only().counts == [.unfinishedTorrent: 1])
        #expect(try await Harness(fixture) { $0.now = { now.addingTimeInterval(700) } }.only().counts == [.finishedTorrent: 1])
    }

    @Test func torrentsOfMotrix() async throws {
        try folder.write(to: fixture.media)
        let file = try fixture.write(folder.metainfo, "torrents/a.torrent")
        let hash = String(repeating: "0a", count: 20)
        func write() throws {
            try fixture.write(Data("""
                \(path(file))
                 dir=\(path(fixture.media))
                 select-file=1-2
                magnet:?xt=urn:btih:\(hash)&dn=Later
                 dir=\(path(fixture.media))

                """.utf8), Fixture.motrix + "download.session")
        }
        try write()
        #expect(try await Harness(fixture).only() == OtherAppScan.Found(app: .motrix, counts: [.finishedTorrent: 1, .unfinishedTorrent: 1]))
        // aria2's own record says that it is not done.
        try Data("x".utf8).write(to: fixture.media.appending(path: "Album.aria2"))
        let h = Harness(fixture)
        #expect(try await h.importAll() == OtherAppImportSummary(imported: [.unfinishedTorrent: 2], continued: 1))
        let job = try #require(await h.inserter.jobs.first { $0.name == "Album" })
        #expect(job.torrent?.files.map(\.wanted) == [true, true, false])
        #expect(try await h.check(job) == 3 * Int64(piece))
    }

    @Test func aria2WithoutASession() async throws {
        try fixture.write(Data("dir=/tmp\n".utf8), ".config/aria2/aria2.conf")
        #expect(try await Harness(fixture).only().problem == .noSession)
        try aria("")
        #expect(try await Harness(fixture).only() == OtherAppScan.Found(app: .aria2))
        try fixture.write(Data([0x1F, 0x8B, 8, 0]), ".aria2/list.txt")
        #expect(try await Harness(fixture).only().problem == .compressed)
        try FileManager.default.removeItem(at: fixture.home.appending(path: ".aria2/list.txt"))
        #expect(try await Harness(fixture).only() == OtherAppScan.Found(app: .aria2))
    }

    // MARK: Hostile input

    @Test func pathsCannotLeaveTheirFolder() async throws {
        let secret = fixture.directory.url.appending(path: "secret.bin")
        try Data(count: 500).write(to: secret)
        try aria("""
            https://a.example/one
             out=../secret.bin
             dir=\(path(fixture.media))
            https://a.example/two
             out=\(path(secret))
             dir=\(path(fixture.media))
            https://a.example/three
             dir=\(path(fixture.media))/../
             out=secret.bin
            https://a.example/%2e%2e%2fsecret.bin
             dir=\(path(fixture.media))

            """)
        try fixture.addQBittorrent(single, Fixture.resume(single, at: fixture.media, ["mapped_files": .list([.string("../secret.bin")])]))
        try fixture.addTransmission(folder, ["destination": .string(path(fixture.media)), "progress": .object(["blocks": .string("all")]),
                                             "files": .list(["/etc/hosts", "../secret.bin", "Album/..\0/x"].map(Bencode.string))])
        let h = Harness(fixture)
        let summary = try await h.importAll()
        #expect(summary.imported == [.unfinished: 4, .unfinishedTorrent: 2] && summary.continued == 0)
        for job in await h.inserter.jobs {
            #expect(!job.name.contains("/") && job.finalPath == nil && !job.destinationDirectory.contains(".."))
        }
    }

    @Test func aSavePathThatIsAFileOrAnAppsFolderIsNotUsed() async throws {
        let file = fixture.media.appending(path: "file")
        try Data(count: 10).write(to: file)
        try fixture.addTransmission(single, ["destination": .string(path(file))])
        try fixture.addTransmission(folder, ["destination": .string(path(fixture.paths.dataDirectory))])
        let relative = TorrentFixture.single("r", size: 1_000, seed: 9)
        try fixture.addTransmission(relative, ["destination": .string("Downloads")])
        let h = Harness(fixture)
        #expect(try await h.importAll().imported == [.unfinishedTorrent: 3])
        #expect(await h.inserter.jobs.allSatisfy { $0.destinationDirectory == path(fixture.paths.defaultDownloadDirectory) })
    }

    @Test func damagedFilesAreLeftOutOneByOne() async throws {
        let bad: [Data] = [Data(), Data("d".utf8), single.metainfo.dropLast(40), Data("d4:infod6:lengthi-5eee".utf8),
                           Data("d4:info99999999999:".utf8), Data(repeating: UInt8(ascii: "l"), count: 100_000)]
        for (index, data) in bad.enumerated() { try fixture.write(data, Fixture.transmission + "Torrents/bad\(index).torrent") }
        try fixture.write(Data(count: 11 << 20), Fixture.transmission + "Torrents/huge.torrent")
        try FileManager.default.createDirectory(at: fixture.home.appending(path: Fixture.transmission + "Torrents/folder.torrent"), withIntermediateDirectories: true)
        #expect(mkfifo(path(fixture.home) + "/" + Fixture.transmission + "Torrents/pipe.torrent", 0o644) == 0)
        try fixture.addTransmission(single, nil)
        try fixture.write(Data("d8:progressd6:blocks3:al".utf8), Fixture.transmission + "Resume/\(single.infoHashHex).resume")
        let h = Harness(fixture)
        #expect(try await h.only() == OtherAppScan.Found(app: .transmission, counts: [.unfinishedTorrent: 1], leftOut: [.noTorrent: bad.count + 3]))
        #expect(try await h.importAll().imported == [.unfinishedTorrent: 1])
    }

    @Test func thousandsOfEntries() async throws {
        let session = (0..<6_000).map { "https://a.example/f\($0).bin\n dir=\(path(fixture.media))\n" }.joined()
        try aria(session)
        let h = Harness(fixture, limit: 5_000)
        #expect(try await h.only().counts == [.unfinished: 6_000])
        let summary = try await h.importAll()
        #expect(summary.imported == [.unfinished: 5_000] && summary.leftOut == [.tooMany: 1_000])
        // The rest the next time.
        #expect(try await h.importAll().imported == [.unfinished: 1_000])
        #expect(Set(await h.inserter.jobs.map(\.queueIndex)).count == 6_000)
    }

    // MARK: Several apps, and stopping

    @Test func aCompleteTorrentTakesThePlaceOfAnUnfinishedOne() async throws {
        try fixture.addTransmission(single, ["destination": .string("/nonexistent/x")])
        try single.write(to: fixture.media)
        try fixture.addDeluge([(single, Fixture.resume(single, at: fixture.media))])
        let h = Harness(fixture)
        #expect(try await h.importer.scan().apps.map(\.counts) == [[.unfinishedTorrent: 1], [.finishedTorrent: 1]])
        #expect(try await h.importAll() == OtherAppImportSummary(imported: [.finishedTorrent: 1], leftOut: [.repeated: 1]))
        #expect(try await h.job().origin == .otherApp(name: "Deluge"))

        // Only what was chosen.
        let other = Harness(fixture)
        _ = try await other.importer.importDownloads(from: [.transmission])
        #expect(try await other.job().origin == .otherApp(name: "Transmission"))
    }

    @Test func stoppingLeavesNothing() async throws {
        try fixture.writePart(folder, 0, bytes: 1_000, to: "Album/a.bin.part")
        try fixture.writePart(single, bytes: 1_000, to: "disk image.iso.part")
        for torrent in [folder, single] { try fixture.addTransmission(torrent, ["destination": .string(path(fixture.media))]) }
        let before = try fixture.fingerprints()
        let clones = Mutex(0)
        let h = Harness(fixture) { hooks in
            let clone = hooks.clone
            hooks.clone = { source, target in
                // The second time somebody presses Stop.
                if clones.withLock({ $0 += 1; return $0 }) == 2 { withUnsafeCurrentTask { $0?.cancel() } }
                return clone(source, target)
            }
        }
        let work = Task { try await h.importAll() }
        await #expect(throws: CancellationError.self) { try await work.value }
        #expect(clones.withLock { $0 } == 2)
        #expect(await h.inserter.jobs.isEmpty && h.saved.isEmpty)
        #expect(try FileManager.default.contentsOfDirectory(atPath: path(fixture.media)).sorted() == ["Album", "disk image.iso.part"])
        try fixture.expectUnchanged(before)
    }

    // MARK: After a crash

    /// A whole torrent, the start of another in a folder, and the start of one of a single file.
    private func threeTorrents() throws {
        let whole = TorrentFixture.single("whole.bin", size: Int64(piece) + 9, seed: 7)
        try whole.write(to: fixture.media)
        try fixture.writePart(folder, 0, bytes: 1_000, to: "Album/a.bin.part")
        try fixture.writePart(single, bytes: 1_000, to: "disk image.iso.part")
        try fixture.addTransmission(whole, ["destination": .string(path(fixture.media)), "progress": .object(["blocks": .string("all")])])
        for torrent in [folder, single] { try fixture.addTransmission(torrent, ["destination": .string(path(fixture.media))]) }
    }

    @Test func whatACrashedImportMadeIsTakenBackAtTheNextLaunch() async throws {
        try threeTorrents()
        let before = try fixture.fingerprints()
        let first = Harness(fixture, dies: true)
        let (jobs, work) = try await first.importUntilItDies()
        defer { work.cancel() }
        #expect(jobs.count == 3 && first.copies == ["Album.macdmpart", "disk image.iso.macdmpart"] && first.saved.count == 5)
        #expect(first.journals.count == 1)
        let entries = first.journals.flatMap { $0.entries() }
        #expect(Set(entries.map(\.job)) == Set(jobs.map(\.id)) && entries.compactMap(\.hash).count == 3 && entries.compactMap(\.copy).count == 2)

        // The next launch: the list has none of them.
        let second = Harness(fixture)
        await second.importer.recover()
        #expect(second.copies.isEmpty && second.saved.isEmpty && second.journals.isEmpty)
        try fixture.expectUnchanged(before)
        #expect(try FileManager.default.contentsOfDirectory(atPath: path(fixture.media)).sorted() == ["Album", "disk image.iso.part", "whole.bin"])
        // And then everything can be imported.
        #expect(try await second.importAll() == OtherAppImportSummary(imported: [.finishedTorrent: 1, .unfinishedTorrent: 2], continued: 2))
    }

    @Test func whatTheListHasIsKeptAfterACrash() async throws {
        try threeTorrents()
        let first = Harness(fixture, dies: true)
        let (jobs, work) = try await first.importUntilItDies()
        defer { work.cancel() }
        // The list was on the disk with two of them when the app died.
        let kept = jobs.filter { $0.name != "Album" }
        let second = Harness(fixture, existing: kept)
        await second.importer.recover()
        #expect(second.copies == ["disk image.iso.macdmpart"] && second.saved.count == 3 && second.journals.isEmpty)
        #expect(try await second.check(try #require(kept.first { $0.name == "disk image.iso" })) == 0)
        // Only once in a run: what an import of this run makes is not taken for what a crash left.
        #expect(try await second.importAll().imported == [.unfinishedTorrent: 1])
        await second.importer.recover()
        #expect(second.copies == ["Album.macdmpart", "disk image.iso.macdmpart"])
    }

    @Test func anImportThatEndsKeepsItsJournalOnlyUntilTheListIsSaved() async throws {
        try threeTorrents()
        let saving = Harness(fixture, saves: true)
        #expect(try await saving.importAll().total == 3 && saving.journals.isEmpty)
        #expect(!FileManager.default.fileExists(atPath: path(ImportJournal.directory(fixture.paths))))

        let other = try OtherAppFixture()
        let whole = TorrentFixture.single("whole.bin", size: Int64(piece) + 9, seed: 7)
        try whole.write(to: other.media)
        try other.addTransmission(whole, ["destination": .string(path(other.media)), "progress": .object(["blocks": .string("all")])])
        // Not known to be saved: the next launch looks.
        let unsaved = Harness(other)
        #expect(try await unsaved.importAll().total == 1 && unsaved.journals.count == 1)
        // Nothing new: nothing to write down.
        #expect(try await unsaved.importAll().total == 0 && unsaved.journals.count == 1)
    }

    @Test func aStoppedImportLeavesNoJournal() async throws {
        try threeTorrents()
        let clones = Mutex(0)
        /// For a file cloned into the folder of a copy: whether that folder was written down by then.
        let seen = Mutex<[Bool]>([])
        let paths = fixture.paths
        let h = Harness(fixture) { hooks in
            let clone = hooks.clone
            hooks.clone = { source, target in
                if let range = target.range(of: ".macdmpart/") {
                    let folder = String(target[..<range.upperBound].dropLast())
                    seen.withLock { $0.append(ImportJournal.leftBehind(paths).flatMap { $0.entries() }.contains { $0.copy == folder }) }
                }
                if clones.withLock({ $0 += 1; return $0 }) == 2 { withUnsafeCurrentTask { $0?.cancel() } }
                return clone(source, target)
            }
        }
        let work = Task { try await h.importAll() }
        await #expect(throws: CancellationError.self) { try await work.value }
        #expect(seen.withLock { $0 } == [true])
        #expect(h.journals.isEmpty && h.copies.isEmpty && h.saved.isEmpty)
    }

    /// The journal is a file like any other: what it names is deleted only when it is a partial download
    /// of MacDM's own, and still the one that was made.
    @Test func aJournalCannotMakeMacDMDeleteAnythingElse() async throws {
        try threeTorrents()
        let media = path(fixture.media)
        let first = Harness(fixture, dies: true)
        let (_, work) = try await first.importUntilItDies()
        defer { work.cancel() }
        // Something else has come to be where a copy was.
        try FileManager.default.removeItem(atPath: media + "/Album.macdmpart")
        try FileManager.default.createDirectory(atPath: media + "/Album.macdmpart", withIntermediateDirectories: false)
        try Data("mine".utf8).write(to: URL(filePath: media + "/Album.macdmpart/keep.txt"))
        // And a journal that names the other app's files, and a folder of its own.
        var info = stat()
        #expect(lstat(media + "/whole.bin", &info) == 0)
        let hostile = ImportJournal(paths: fixture.paths)
        try hostile.add(ImportJournal.Entry(job: UUID(), copy: media + "/whole.bin", device: Int64(info.st_dev), inode: UInt64(info.st_ino), folder: media))
        #expect(lstat(media + "/Album", &info) == 0)
        try hostile.add(ImportJournal.Entry(job: UUID(), hash: "../../jobs", copy: media + "/Album", device: Int64(info.st_dev), inode: UInt64(info.st_ino)))
        try hostile.add(ImportJournal.Entry(job: UUID(), copy: "Album.macdmpart", device: 0, inode: 0, folder: "Album"))
        try Data("{\"job\":7}\nnot a line\n{\"job\":\"".utf8).write(to: ImportJournal.directory(fixture.paths).appending(path: "torn.jsonl"))
        try Data("x".utf8).write(to: fixture.paths.jobsFile)
        let before = try fixture.fingerprints()

        let second = Harness(fixture)
        await second.importer.recover()
        try fixture.expectUnchanged(before)
        #expect(second.copies == ["Album.macdmpart"] && FileManager.default.fileExists(atPath: media + "/Album.macdmpart/keep.txt"))
        #expect(FileManager.default.fileExists(atPath: path(fixture.paths.jobsFile)) && second.journals.isEmpty)
    }

    @Test func aDiskThatCannotCloneStartsFromTheBeginning() async throws {
        try fixture.writePart(single, bytes: 1_000, to: "disk image.iso.part")
        try fixture.addTransmission(single, ["destination": .string(path(fixture.media))])
        let h = Harness(fixture) { $0.supportsCloning = { _ in false } }
        let summary = try await h.importAll()
        #expect(summary.continued == 0 && summary.notContinued.values.reduce(0, +) == 1 && summary.total == 1)
        #expect(try await h.job().torrent?.path == nil)
        #expect(try FileManager.default.contentsOfDirectory(atPath: path(fixture.media)) == ["disk image.iso.part"])
    }

    @Test func aLockedPartialFileIsClonedAndLeavesNothing() async throws {
        try fixture.writePart(single, bytes: 2 * Int64(piece), to: "disk image.iso.part")
        let file = path(fixture.media) + "/disk image.iso.part"
        try fixture.addTransmission(single, ["destination": .string(path(fixture.media))])
        #expect(chflags(file, UInt32(UF_IMMUTABLE)) == 0)
        defer {
            for name in (try? FileManager.default.contentsOfDirectory(atPath: path(fixture.media))) ?? [] { chflags(path(fixture.media) + "/" + name, 0) }
        }
        let h = Harness(fixture)
        #expect(try await h.importAll() == OtherAppImportSummary(imported: [.unfinishedTorrent: 1], continued: 1))
        #expect(try await h.check(try await h.job()) == 2 * Int64(piece))
        // The original is still locked.
        var info = stat()
        #expect(lstat(file, &info) == 0 && info.st_flags & UInt32(UF_IMMUTABLE) != 0)
    }

    @Test(.timeLimit(.minutes(1))) func longListsOfFilesTakeNoTime() async throws {
        let file = try fixture.write(folder.metainfo, "torrents/a.torrent")
        let many = Array(repeating: "1-100000", count: 200_000).joined(separator: ",")
        let names = Array(repeating: " index-out=1=\(String(repeating: "n", count: 40))", count: 200_000).joined(separator: "\n")
        try aria("\(path(file))\n dir=\(path(fixture.media))\n select-file=\(many)\n\(names)\n")
        let start = ContinuousClock.now
        #expect(try await Harness(fixture).only().counts == [.unfinishedTorrent: 1])
        #expect(ContinuousClock.now - start < .seconds(20))
    }

    @Test func aSlashInTheNameOfALinkMakesNoFolder() async throws {
        try FileManager.default.createDirectory(at: fixture.media.appending(path: "a"), withIntermediateDirectories: true)
        try Data(count: 500).write(to: fixture.media.appending(path: "a/b.zip"))
        try aria("https://a.example/x/a%2Fb.zip\n dir=\(path(fixture.media))\n")
        let h = Harness(fixture)
        #expect(try await h.importAll().imported == [.unfinished: 1])
        let job = try await h.job()
        #expect(job.destinationDirectory == path(fixture.media) && job.finalPath == nil && !job.name.contains("/"))
    }

    @Test func anUnfinishedFileThatNobodyWantsKeepsItsOwnName() async throws {
        try folder.write(to: fixture.media)
        try FileManager.default.moveItem(at: fixture.media.appending(path: "Album/c.bin"), to: fixture.media.appending(path: "Album/c.bin.!qB"))
        try fixture.addQBittorrent(folder, Fixture.resume(folder, at: fixture.media, pieces: [0, 1, 2, 3], [
            "file_priority": .list([.integer(4), .integer(4), .integer(0)])]))
        let h = Harness(fixture)
        #expect(try await h.importAll().imported == [.finishedTorrent: 1])
        let job = try await h.job()
        #expect(job.torrent?.files.map(\.path) == [["a.bin"], ["sub", "b.bin"], ["c.bin"]])
        // It seeds, without the piece that ends in the file nobody wants.
        #expect(try await h.check(job) == 3 * Int64(piece))
    }

    @Test func aFileCannotTakeTheNameOfAFolder() async throws {
        for (index, name) in ["Album/x", "Album/x.txt", "Album/y"].enumerated() { try fixture.writePart(folder, index, bytes: 10, to: name) }
        try fixture.addTransmission(folder, ["destination": .string(path(fixture.media)),
                                             "files": .list(["Album/x", "Album/X/b.bin", "Album/y"].map(Bencode.string))])
        let h = Harness(fixture)
        #expect(try await h.importAll().continued == 1)
        let job = try await h.job()
        #expect(job.torrent?.files.map(\.path) == [["a.bin"], ["sub", "b.bin"], ["c.bin"]])
        #expect(try await h.check(job) == 0)
    }

    @Test func theFolderAroundAnAppsOwnDataIsNoTorrent() async throws {
        // A torrent whose folder would be the one in which Transmission keeps its list.
        let bad = TorrentFixture.multiple("Transmission", [.init(["a.bin"], size: 1_000, seed: 6)])
        let around = TorrentFixture.multiple("Library", [.init(["a.bin"], size: 1_000, seed: 7)])
        try bad.write(to: fixture.home.appending(path: "Library/Application Support"))
        try around.write(to: fixture.home)
        try fixture.addTransmission(bad, ["destination": .string(path(fixture.home) + "/Library/Application Support"), "progress": .object(["blocks": .string("all")])])
        try fixture.addTransmission(around, ["destination": .string(path(fixture.home)), "progress": .object(["blocks": .string("all")])])
        let h = Harness(fixture)
        #expect(try await h.importAll().imported == [.unfinishedTorrent: 2])
        #expect(await h.inserter.jobs.allSatisfy { $0.finalPath == nil })
    }

    @Test func aTorrentBehindASymbolicLinkIsCloned() async throws {
        try folder.write(to: fixture.media.appending(path: "real"))
        try FileManager.default.createSymbolicLink(atPath: path(fixture.media) + "/Album", withDestinationPath: path(fixture.media) + "/real/Album")
        try fixture.addTransmission(folder, ["destination": .string(path(fixture.media)), "progress": .object(["blocks": .string("all")])])
        let before = try fixture.fingerprints()
        let h = Harness(fixture)
        #expect(try await h.importAll() == OtherAppImportSummary(imported: [.unfinishedTorrent: 1], continued: 1))
        #expect(try await h.check(try await h.job()) == folder.totalLength)
        try fixture.expectUnchanged(before)
    }

    @Test func whatIsCountedIsWhatIsImported() async throws {
        try Data(count: 500).write(to: fixture.media.appending(path: "done.zip"))
        let entry = "https://a.example/done.zip\n dir=\(path(fixture.media))\n"
        try aria(entry + " pause=true\n" + entry)
        let h = Harness(fixture)
        let found = try await h.only()
        #expect(found.counts == [.finished: 1] && found.leftOut == [.repeated: 1])
        let summary = try await h.importAll()
        #expect(summary.imported == found.counts && summary.leftOut == found.leftOut)
    }

    @Test func aCompleteTorrentIsKnownByAllItsHashesOnceItHasTakenAPlace() async throws {
        let hybrid = TorrentFixture.version2("both.bin", [.init(["both.bin"], size: 100_000)], .hybrid)
        func magnet(_ topic: String) -> Data { Data("magnet:?xt=urn:\(topic)&dn=m".utf8) }
        let state = try TorrentDescription(hybrid.metainfo).state
        let v1 = try #require(state.infoHashV1), v2 = try #require(state.infoHashV2)
        try hybrid.write(to: fixture.media)
        try fixture.write(magnet("btih:\(v1)"), Fixture.transmission + "Torrents/a.magnet")
        try fixture.addQBittorrent(hybrid, Fixture.resume(hybrid, at: fixture.media))
        try fixture.write(Data("\(String(decoding: magnet("btmh:1220\(v2)"), as: UTF8.self))\n dir=\(path(fixture.media))\n".utf8), Fixture.motrix + "download.session")
        #expect(try await Harness(fixture).importAll() == OtherAppImportSummary(imported: [.finishedTorrent: 1], leftOut: [.repeated: 2]))
    }

    @Test func aTorrentAddedMeanwhileIsNotAddedTwice() async throws {
        try fixture.writePart(single, bytes: 1_000, to: "disk image.iso.part")
        try fixture.addTransmission(single, ["destination": .string(path(fixture.media))])
        let description = try TorrentDescription(single.metainfo)
        let own = Job(kind: .torrent, name: "own", sources: [Source(url: URL(filePath: "/nowhere"))], destinationDirectory: "/nowhere", torrent: description.state)
        for stops in [false, true] {
            let inserter = RecordingInserter()
            var hooks = ImportHooks()
            let clone = hooks.clone
            hooks.clone = { source, target in
                // The owner adds it by hand while the copy is being made, which saves its torrent file.
                let done = DispatchSemaphore(value: 0)
                Task.detached {
                    await inserter.insert([own])
                    done.signal()
                }
                done.wait()
                if stops { withUnsafeCurrentTask { $0?.cancel() } }
                return clone(source, target)
            }
            let importer = OtherAppImporter(environment: OtherAppEnvironment(
                homeDirectory: fixture.home, paths: fixture.paths, existingJobs: { await inserter.jobs }, inserter: inserter,
                downloadDirectory: { "/nowhere" }), hooks: hooks)
            let result = await Task { try await importer.importDownloads(from: [.transmission]) }.result
            if stops {
                #expect(throws: CancellationError.self) { try result.get() }
            } else {
                #expect(try result.get() == OtherAppImportSummary(leftOut: [.alreadyInMacDM: 1]))
            }
            #expect(await inserter.jobs.map(\.id) == [own.id])
            #expect(FileManager.default.fileExists(atPath: path(fixture.paths.torrentsDirectory) + "/\(single.infoHashHex).torrent"))
            #expect(try FileManager.default.contentsOfDirectory(atPath: path(fixture.media)) == ["disk image.iso.part"])
        }
    }

    @Test func filesFromBeforeQBittorrentUsedItsDatabaseAreNotItsList() async throws {
        // Changing to the database leaves BT_backup as it was.
        try single.write(to: fixture.media)
        try fixture.addQBittorrent(single, Fixture.resume(single, at: fixture.media))
        try fixture.write(Data("SQLite format 3\0".utf8), Fixture.qBittorrent + "torrents.db")
        #expect(try await Harness(fixture).only() == OtherAppScan.Found(app: .qBittorrent, problem: .database))
    }
}
