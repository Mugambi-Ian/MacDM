import Foundation
import MacDMModels
import MacDMTestSupport
import Testing

@testable import MacDMStore

@Suite struct ResumeStoreTests {
    private func state(_ id: UUID) -> ResumeState {
        ResumeState(jobID: id, partPath: "/tmp/a.macdmpart", total: 10, segments: [Segment(start: 0, end: 10)])
    }

    @Test func savesLoadsAndDeletes() throws {
        let temp = try TemporaryDirectory()
        let store = FileResumeStore(paths: temp.paths)
        let id = UUID()
        #expect(try store.load(id) == nil)
        let saved = state(id)
        try store.save(saved)
        #expect(try store.load(id) == saved)
        #expect(try mode(temp.paths.resumeFile(id)) == 0o600)
        store.delete(id)
        store.delete(id)
        #expect(try store.load(id) == nil)
    }

    @Test func rejectsDamagedForeignAndNewerSidecars() throws {
        let temp = try TemporaryDirectory()
        let store = FileResumeStore(paths: temp.paths)
        let id = UUID()
        try write("{", to: temp.paths.resumeFile(id))
        #expect(throws: (any Error).self) { try store.load(id) }
        try MacDMJSON.encoder().encode(state(UUID())).write(to: temp.paths.resumeFile(id))
        #expect(throws: (any Error).self) { try store.load(id) }
        var newer = state(id)
        newer.version = 99
        try store.save(newer)
        #expect(throws: (any Error).self) { try store.load(id) }
    }

    @Test func deletesOnlyOldOrphans() throws {
        let temp = try TemporaryDirectory()
        let store = FileResumeStore(paths: temp.paths)
        try store.deleteOrphans(keeping: [])  // no directory yet
        let known = UUID(), orphan = UUID()
        try store.save(state(known))
        try store.save(state(orphan))
        try write("x", to: temp.paths.resumeDirectory.appending(path: "notes.txt"))

        try store.deleteOrphans(keeping: [known], now: .now.addingTimeInterval(29 * 86_400))
        #expect(try store.load(orphan) != nil)
        try store.deleteOrphans(keeping: [known], now: .now.addingTimeInterval(31 * 86_400))
        #expect(try store.load(orphan) == nil)
        #expect(try store.load(known) != nil)
        #expect(names(in: temp.paths.resumeDirectory).contains("notes.txt"))
    }
}

@Suite struct SettingsStoreTests {
    @Test func firstLaunchGivesDefaultsForThesePaths() async throws {
        let temp = try TemporaryDirectory()
        let store = FileSettingsStore(paths: temp.paths)
        #expect(store.isFirstLaunch)
        #expect(try await store.load() == Settings(paths: temp.paths))
        #expect(!exists(temp.paths.settingsFile))
        try await store.update { _ in }
        #expect(!store.isFirstLaunch)
        try await store.flush()
        #expect(!FileSettingsStore(paths: temp.paths).isFirstLaunch)
    }

    @Test func unknownKeysSurviveARewrite() async throws {
        let temp = try TemporaryDirectory()
        try write("{\"maxRunningJobs\":5,\"fromTheFuture\":{\"a\":[1,true]}}", to: temp.paths.settingsFile)
        let store = FileSettingsStore(paths: temp.paths)
        let settings = try await store.load()
        #expect(settings.maxRunningJobs == 5)
        #expect(settings.downloadDirectory == Settings(paths: temp.paths).downloadDirectory)
        try await store.update { $0.maxRunningJobs = 2 }
        try await store.flush()
        let written = try MacDMJSON.decoder().decode([String: JSONValue].self,
                                                     from: Data(contentsOf: temp.paths.settingsFile))
        #expect(written["fromTheFuture"] == .object(["a": .array([.int(1), .bool(true)])]))
        #expect(written["maxRunningJobs"] == .int(2))
    }

    @Test func savesAreDebouncedByHalfASecond() async throws {
        let temp = try TemporaryDirectory()
        let clock = ManualClock()
        let store = FileSettingsStore(paths: temp.paths, clock: clock)
        try await store.update { _ in }
        try await sleepers(clock, 1)
        try await store.update { $0.maxRunningJobs = 7 }
        #expect(try await store.load().maxRunningJobs == 7)
        await clock.advance(by: .milliseconds(499))
        #expect(!exists(temp.paths.settingsFile))
        await clock.advance(by: .milliseconds(1))
        try await eventually { exists(temp.paths.settingsFile) }
        #expect(try await FileSettingsStore(paths: temp.paths).load().maxRunningJobs == 7)
    }

    @Test func concurrentWritersKeepEachOthersChanges() async throws {
        let temp = try TemporaryDirectory()
        let store = FileSettingsStore(paths: temp.paths)
        try await withThrowingTaskGroup { group in
            for number in 0..<100 {
                group.addTask { try await store.update { $0.feeds.append(Feed(url: URL(string: "https://feeds.example.com/\(number)")!)) } }
                group.addTask { try await store.update { $0.maxRunningJobs += 1 } }
            }
            try await group.waitForAll()
        }
        try await store.flush()
        let written = try await FileSettingsStore(paths: temp.paths).load()
        #expect(written.feeds.count == 100)
        #expect(written.maxRunningJobs == Settings().maxRunningJobs + 100)
    }

    @Test func aDamagedFileIsNeverWrittenOver() async throws {
        let temp = try TemporaryDirectory()
        try write("{\"maxRunningJobs\":\"many\"}", to: temp.paths.settingsFile)
        let store = FileSettingsStore(paths: temp.paths)
        await #expect(throws: (any Error).self) { try await store.update { $0.maxRunningJobs = 2 } }
        try await store.flush()
        #expect(try String(contentsOf: temp.paths.settingsFile, encoding: .utf8) == "{\"maxRunningJobs\":\"many\"}")
    }

    @Test func aDamagedFileCanBeSetAsideBeforeTheFirstSave() async throws {
        let temp = try TemporaryDirectory()
        try write("{\"maxRunningJobs\":\"many\"}", to: temp.paths.settingsFile)
        let store = FileSettingsStore(paths: temp.paths)
        await #expect(throws: (any Error).self) { try await store.load() }
        let aside = try #require(try await store.setAsideDamagedFile())
        #expect(aside.lastPathComponent.hasPrefix("settings.corrupt-"))
        #expect(try String(contentsOf: aside, encoding: .utf8) == "{\"maxRunningJobs\":\"many\"}")
        #expect(!exists(temp.paths.settingsFile))
        #expect(try await store.load() == Settings(paths: temp.paths))
        #expect(try await store.setAsideDamagedFile() == nil)
    }

    @Test func readableOrMissingSettingsAreNotSetAside() async throws {
        let temp = try TemporaryDirectory()
        #expect(try await FileSettingsStore(paths: temp.paths).setAsideDamagedFile() == nil)
        try write("{\"maxRunningJobs\":5}", to: temp.paths.settingsFile)
        #expect(try await FileSettingsStore(paths: temp.paths).setAsideDamagedFile() == nil)
        #expect(exists(temp.paths.settingsFile))
    }
}

@Suite struct HostProfileStoreTests {
    private func profile(_ host: String, _ used: Int) -> HostProfile {
        HostProfile(host: host, bestConnections: 4, lastUsed: Date(timeIntervalSince1970: Double(used)))
    }

    @Test func savesAcrossInstancesAndResets() async throws {
        let temp = try TemporaryDirectory()
        await FileHostProfileStore(paths: temp.paths).save(profile("Example.test", 1))
        let store = FileHostProfileStore(paths: temp.paths)
        #expect(await store.profile(forHost: "example.TEST")?.bestConnections == 4)
        await store.reset()
        #expect(await store.profile(forHost: "example.test") == nil)
        #expect(!exists(temp.paths.hostProfilesFile))
    }

    @Test func keepsAtMostFiveHundredDroppingTheLeastRecentlyUsed() async throws {
        let temp = try TemporaryDirectory()
        let store = FileHostProfileStore(paths: temp.paths)
        for index in 0..<500 { await store.save(profile("h\(index).test", index + 1)) }
        _ = await store.profile(forHost: "h0.test")  // now the most recently used
        await store.save(profile("new.test", 0))
        #expect(await store.profile(forHost: "h0.test") != nil)
        #expect(await store.profile(forHost: "new.test") != nil)
        #expect(await store.profile(forHost: "h1.test") == nil)
        let written = try MacDMJSON.decoder().decode([HostProfile].self,
                                                     from: Data(contentsOf: temp.paths.hostProfilesFile))
        #expect(written.count == 500)
    }

    @Test func damagedFileStartsEmpty() async throws {
        let temp = try TemporaryDirectory()
        try write("[{", to: temp.paths.hostProfilesFile)
        #expect(await FileHostProfileStore(paths: temp.paths).profile(forHost: "a.test") == nil)
    }
}

@Suite struct TorrentStoreTests {
    private let hash = String(repeating: "ab", count: 20)

    @Test func keepsMetainfoPrivateAndDeletesIt() throws {
        let temp = try TemporaryDirectory()
        let store = FileTorrentStore(paths: temp.paths)
        #expect(store.metainfo(hash) == nil)
        try store.save(metainfo: Data("x".utf8), hash)
        #expect(store.metainfo(hash.uppercased()) == Data("x".utf8))
        let file = temp.paths.torrentsDirectory.appending(path: "\(hash).torrent")
        #expect(try mode(file) == 0o600)
        store.delete(hash)
        #expect(!exists(file))
    }

    @Test func aHashCannotNameAnotherFile() throws {
        let temp = try TemporaryDirectory()
        let store = FileTorrentStore(paths: temp.paths)
        let settings = temp.paths.dataDirectory.appending(path: "settings.torrent")
        try write("x", to: settings)
        store.delete("../settings")
        #expect(exists(settings))
        #expect(throws: EngineError.self) { try store.save(metainfo: Data(), "../settings") }
    }

    @Test func deletesOnlyWhatBelongsToNoJob() throws {
        let temp = try TemporaryDirectory()
        let store = FileTorrentStore(paths: temp.paths)
        let folder = temp.paths.torrentsDirectory
        let other = String(repeating: "cd", count: 20)
        for name in ["\(hash).torrent", "\(hash).resume", "\(other).torrent", "\(other).resume", "notes.txt"] {
            try write("x", to: folder.appending(path: name))
        }
        try write("x", to: store.fetchDirectory().appending(path: "a.torrent"))
        store.deleteOrphans(keeping: [hash], fetching: true)
        #expect(names(in: folder) == ["\(hash).resume", "\(hash).torrent", "incoming", "notes.txt"])
        #expect(names(in: temp.paths.incomingTorrentsDirectory) == ["a.torrent"])
        store.deleteOrphans(keeping: [hash], fetching: false)
        #expect(names(in: temp.paths.incomingTorrentsDirectory).isEmpty)
    }
}
