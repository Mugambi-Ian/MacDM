import Foundation
import MacDMModels
import Testing
@testable import MacDM

/// What stands in for GitHub: tests ask nothing of anybody.
actor FakeReleases: ReleaseFetching {
    private(set) var asked = 0
    private var answer: Data?

    init(_ tag: String? = nil) { answer = tag.map(Self.json) }

    static func json(_ tag: String) -> Data {
        Data(#"{"tag_name":"\#(tag)","html_url":"https://github.com/Mugambi-Ian/MacDM/releases/tag/\#(tag)","draft":false}"#.utf8)
    }

    func publish(_ tag: String?) { answer = tag.map(Self.json) }
    func answer(_ data: Data) { answer = data }

    func latest() async throws -> Data {
        asked += 1
        guard let answer else { throw UpdateError.unavailable }
        return answer
    }
}

/// The check for a new version (spec/05 section 16).
@MainActor
struct UpdateTests {
    private final class Told {
        var notices: [UpdateNotice] = []
        var isOn = true
    }

    private let time = ManualDesktopClock()
    private let told = Told()
    private let memory = UpdateMemory.inMemory()

    private func checker(_ releases: FakeReleases, current: String = "1.0") -> UpdateChecker {
        let told = told
        return UpdateChecker(releases: releases, clock: time.clock, memory: memory, current: current,
                             isOn: { told.isOn }, present: { told.notices.append($0) })
    }

    private func eventually(_ condition: () async -> Bool, sourceLocation: SourceLocation = #_sourceLocation) async {
        for _ in 0..<300 {
            if await condition() { return }
            try? await Task.sleep(for: .milliseconds(10))
        }
        Issue.record("Condition not met in time", sourceLocation: sourceLocation)
    }

    /// Lets the loop reach its next sleep, then moves the clock.
    private func pass(_ duration: Duration) async {
        try? await Task.sleep(for: .milliseconds(30))
        await time.advance(duration)
        try? await Task.sleep(for: .milliseconds(30))
    }

    private var page: URL { URL(string: "https://github.com/Mugambi-Ian/MacDM/releases/tag/v1.1")! }

    // MARK: Versions

    @Test func versionsAreComparedByNumber() throws {
        func version(_ text: String) throws -> AppVersion { try #require(AppVersion(text)) }
        #expect(try version("1.10") > version("1.9"))
        #expect(try version("v1.0.1") > version("1.0"))
        #expect(try version("2") > version("1.99.99"))
        #expect(try version("1.0") == version("v1.0.0"))
        #expect(try !(version("1.0") < version("1.0")))
        for text in ["", "v", "1.", "1..2", "1.0-beta", "one", "1.0 (2)", "-1", "1.2.3.4.5", "١.٠", "9999999"] {
            #expect(AppVersion(text) == nil, "\(text)")
        }
    }

    @Test func aReleaseIsReadFromGitHubsAnswer() throws {
        let release = try #require(Release(json: FakeReleases.json("v1.1")))
        #expect(release.version == "1.1")
        #expect(release.page == page)
        #expect(Release(json: Data("{}".utf8)) == nil)
        #expect(Release(json: Data(#"{"tag_name":"nightly"}"#.utf8)) == nil)
        #expect(Release(json: Data("<html>".utf8)) == nil)
    }

    /// Whatever the answer says, only a page of MacDM's own releases is opened.
    @Test(arguments: ["https://example.com/evil", "https://github.com/Someone/Else/releases/tag/v9",
                      "file:///Applications", "javascript:alert(1)", ""])
    func aForeignPageIsNeverOpened(address: String) throws {
        let json = Data(#"{"tag_name":"v1.1","html_url":"\#(address)"}"#.utf8)
        #expect(try #require(Release(json: json)).page == Releases.page)
        #expect(try #require(Release(json: Data(#"{"tag_name":"v1.1"}"#.utf8))).page == Releases.page)
    }

    // MARK: When the owner asks

    @Test func askingTellsTheOutcomeWhateverItIs() async {
        let releases = FakeReleases("v1.1")
        let checker = checker(releases)
        await checker.check(manual: true)
        #expect(told.notices == [.available(version: "1.1", current: "1.0", page: page)])

        await releases.publish("v1.0")
        await checker.check(manual: true)
        #expect(told.notices.last == .current("1.0"))

        await releases.publish(nil)
        await checker.check(manual: true)
        #expect(told.notices.last == .failed)
        #expect(told.notices.count == 3)
    }

    @Test func askingWorksWithTheAutomaticCheckOff() async {
        told.isOn = false
        await checker(FakeReleases("v2.0")).check(manual: true)
        #expect(told.notices.count == 1)
    }

    @Test func anOlderOrUnreadableReleaseIsNotOffered() async {
        let releases = FakeReleases("v0.9")
        let checker = checker(releases, current: "1.0")
        await checker.check(manual: true)
        #expect(told.notices == [.current("1.0")])
        await releases.answer(Data(#"{"tag_name":"v2.0-beta"}"#.utf8))
        await checker.check(manual: true)
        #expect(told.notices.last == .failed)
    }

    // MARK: By itself

    @Test func nothingIsAskedUntilTheOwnerTurnsItOn() async {
        told.isOn = false
        let releases = FakeReleases("v1.1")
        let checker = checker(releases)
        checker.start()
        await pass(UpdateChecker.firstDelay)
        for _ in 0..<50 { await pass(UpdateChecker.pace) }
        #expect(await releases.asked == 0)
        #expect(told.notices.isEmpty)

        // Turned on, the next look asks.
        told.isOn = true
        await pass(UpdateChecker.pace)
        await eventually { await releases.asked == 1 }
        checker.stop()
    }

    @Test func onceADayAndEachReleaseIsToldOnce() async {
        let releases = FakeReleases("v1.1")
        let checker = checker(releases)
        checker.start()
        await pass(.seconds(29))
        #expect(await releases.asked == 0)
        await pass(.seconds(1))
        await eventually { told.notices.count == 1 }
        #expect(told.notices == [.available(version: "1.1", current: "1.0", page: page)])

        // The rest of the day: nothing.
        for _ in 0..<23 { await pass(UpdateChecker.pace) }
        #expect(await releases.asked == 1)
        // The next day it asks again and says nothing about the same release.
        await pass(UpdateChecker.pace)
        await eventually { await releases.asked == 2 }
        #expect(told.notices.count == 1)

        // A newer one is told.
        await releases.publish("v1.2")
        for _ in 0..<24 { await pass(UpdateChecker.pace) }
        await eventually { told.notices.count == 2 }
        #expect(await releases.asked == 3)
        checker.stop()
    }

    @Test func byItselfItSaysNothingWhenThereIsNothingNewOrNoAnswer() async {
        let releases = FakeReleases("v1.0")
        let checker = checker(releases)
        checker.start()
        await pass(UpdateChecker.firstDelay)
        await eventually { await releases.asked == 1 }

        // No answer: tried again at the next look, not a day later, and still nothing is said.
        await releases.publish(nil)
        for _ in 0..<24 { await pass(UpdateChecker.pace) }
        await eventually { await releases.asked == 2 }
        await pass(UpdateChecker.pace)
        await eventually { await releases.asked == 3 }
        #expect(told.notices.isEmpty)
        checker.stop()
    }

    @Test func aCheckFromAnEarlierLaunchCounts() async {
        memory.setLastCheck(time.now.addingTimeInterval(-3_600))
        let releases = FakeReleases("v1.1")
        let checker = checker(releases)
        checker.start()
        await pass(UpdateChecker.firstDelay)
        for _ in 0..<22 { await pass(UpdateChecker.pace) }
        #expect(await releases.asked == 0)
        await pass(UpdateChecker.pace)
        await eventually { await releases.asked == 1 }
        checker.stop()
    }

    @Test func afterStopNothingIsAsked() async {
        let releases = FakeReleases("v1.1")
        let checker = checker(releases)
        checker.start()
        checker.stop()
        await pass(UpdateChecker.firstDelay)
        await pass(UpdateChecker.pace)
        #expect(await releases.asked == 0)
    }

    // MARK: In the app

    @Test func theSettingIsOffAtFirstAndIsKept() throws {
        #expect(!Settings().checkForUpdates)
        var settings = Settings()
        settings.checkForUpdates = true
        let saved = try JSONEncoder().encode(settings)
        #expect(try JSONDecoder().decode(Settings.self, from: saved).checkForUpdates)
    }

    @Test func testsAndRunsWithoutSystemHooksAskNobody() async {
        #expect(DesktopDependencies.make(environment: [SystemHooks.variable: "1"]).releases is InertReleases)
        #expect(DesktopDependencies.make(environment: ["XCTestConfigurationFilePath": "/x"]).releases is InertReleases)
        #expect(DesktopDependencies.make(environment: [:]).releases is GitHubReleases)
        // The fixture every other test uses.
        let fixture = DesktopFixture()
        fixture.desktop.checkForUpdates()
        await eventually { fixture.model.updateNotice != nil }
        #expect(fixture.model.updateNotice == .failed)
    }

    @Test func theMenuItemAndTheToggleReachTheChecker() async {
        let fixture = DesktopFixture()
        let releases = FakeReleases("v1.1")
        fixture.model.installDesktop(DesktopDependencies(
            pasteboard: fixture.pasteboard, notifications: fixture.centre, dockTile: fixture.dock, loginItem: fixture.login,
            clock: fixture.time.clock, releases: releases, updateMemory: .inMemory(), version: "1.0"))
        let desktop = fixture.model.desktop!

        desktop.setChecksForUpdates(true)
        #expect(fixture.model.settings.checkForUpdates)
        await eventually { fixture.model.updateNotice != nil }
        #expect(fixture.model.updateNotice == .available(version: "1.1", current: "1.0", page: page))
        #expect(fixture.model.updateNotice?.title == "MacDM 1.1 is available")

        // Told once; asking again tells again.
        fixture.model.updateNotice = nil
        desktop.setChecksForUpdates(false)
        desktop.setChecksForUpdates(true)
        try? await Task.sleep(for: .milliseconds(100))
        #expect(fixture.model.updateNotice == nil)
        #expect(await releases.asked == 1)
        desktop.checkForUpdates()
        await eventually { fixture.model.updateNotice != nil }
        #expect(await releases.asked == 2)
    }
}
