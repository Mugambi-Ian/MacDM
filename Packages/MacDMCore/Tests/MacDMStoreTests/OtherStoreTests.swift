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
        await store.save(Settings(paths: temp.paths))
        #expect(!store.isFirstLaunch)
        try await store.flush()
        #expect(!FileSettingsStore(paths: temp.paths).isFirstLaunch)
    }

    @Test func unknownKeysSurviveARewrite() async throws {
        let temp = try TemporaryDirectory()
        try write("{\"maxRunningJobs\":5,\"fromTheFuture\":{\"a\":[1,true]}}", to: temp.paths.settingsFile)
        let store = FileSettingsStore(paths: temp.paths)
        var settings = try await store.load()
        #expect(settings.maxRunningJobs == 5)
        #expect(settings.downloadDirectory == Settings(paths: temp.paths).downloadDirectory)
        settings.maxRunningJobs = 2
        await store.save(settings)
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
        var settings = Settings(paths: temp.paths)
        await store.save(settings)
        try await sleepers(clock, 1)
        settings.maxRunningJobs = 7
        await store.save(settings)
        #expect(try await store.load().maxRunningJobs == 7)
        await clock.advance(by: .milliseconds(499))
        #expect(!exists(temp.paths.settingsFile))
        await clock.advance(by: .milliseconds(1))
        try await eventually { exists(temp.paths.settingsFile) }
        #expect(try await FileSettingsStore(paths: temp.paths).load().maxRunningJobs == 7)
    }

    @Test func damagedFileThrowsAndIsKeptWhenReplaced() async throws {
        let temp = try TemporaryDirectory()
        try write("{\"maxRunningJobs\":\"many\"}", to: temp.paths.settingsFile)
        let store = FileSettingsStore(paths: temp.paths)
        await #expect(throws: (any Error).self) { try await store.load() }
        await store.save(Settings(paths: temp.paths))
        try await store.flush()
        #expect(names(in: temp.paths.dataDirectory).contains { $0.hasPrefix("settings.corrupt-") })
        #expect(try await FileSettingsStore(paths: temp.paths).load() == Settings(paths: temp.paths))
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
