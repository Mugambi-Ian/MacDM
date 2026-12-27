import Foundation
import MacDMModels
import MacDMPost
import MacDMTestSupport
import Synchronization
import Testing
@testable import MacDM

private struct NoTools: ToolLocating {
    var found: [ExternalTool: String] = [:]
    func locate(_ tool: ExternalTool, preferredPath: String?) async -> ToolLocation? {
        found[tool].map { ToolLocation(path: $0) }
    }
}

private final class Calls: Sendable {
    private let log = Mutex<[String]>([])
    var all: [String] { log.withLock { $0 } }
    func add(_ call: String) { log.withLock { $0.append(call) } }
}

private struct RecordingSystem: MacDMModels.SystemActions {
    let calls: Calls
    func open(_ file: URL) async {}
    func reveal(_ files: [URL]) async {}
    func moveToTrash(_ item: URL) async throws {}
    func downloadFinished(_ file: URL) async {}
    func sleep() async throws { calls.add("sleep") }
    func shutDown() async throws { calls.add("shutDown") }
    func quit() async { calls.add("quit") }
}

@MainActor
private func afterDownload(_ fixture: DesktopFixture, tools: NoTools = NoTools(), unpacksRar: Bool = true) -> AfterDownloadModel {
    fixture.model.support.secrets = MemorySecretStore()
    return AfterDownloadModel(app: fixture.model, tools: tools, unpacksRar: { _ in unpacksRar })
}

@MainActor
@Suite struct AfterDownloadSettingsTests {
    @Test func aCommandIsSwitchedOnOnlyAfterItsTextWasShown() async {
        let fixture = DesktopFixture()
        let state = afterDownload(fixture)
        state.setCommandText("echo one")
        state.setCommandEnabled(true)
        #expect(!fixture.model.settings.postCommand.enabled)
        #expect(state.question == .enable("echo one"))

        // Changed while the question was open: the old agreement does not carry over.
        let shown = state.question!
        state.setCommandText("echo two")
        await state.confirm(shown)
        #expect(!fixture.model.settings.postCommand.enabled)

        state.setCommandEnabled(true)
        await state.confirm(state.question!)
        #expect(fixture.model.settings.postCommand.enabled)
        state.setCommandText("echo three")
        #expect(!fixture.model.settings.postCommand.enabled)
        state.setCommandText("  ")
        state.setCommandEnabled(true)
        #expect(state.question == nil && !fixture.model.settings.postCommand.enabled)
    }

    @Test func testingACommandThatIsOffAsksFirst() async {
        let fixture = DesktopFixture()
        let state = afterDownload(fixture)
        state.setCommandText(#"printf 'hello %s' "$MACDM_STATUS""#)
        state.requestTest()
        #expect(state.commandOutput == nil)
        await state.confirm(state.question!)
        #expect(state.commandOutput == "hello completed")
        #expect(!fixture.model.settings.postCommand.enabled)
    }

    @Test func theWebhookAddressGoesToTheSecretStoreOnly() throws {
        let fixture = DesktopFixture()
        let state = afterDownload(fixture)
        #expect(state.setWebhookURL("http://example.com/hook") != nil)
        #expect(!fixture.model.settings.webhook.hasURL)
        #expect(state.setWebhookURL(" https://example.com/hook?key=abc ") == nil)
        #expect(state.webhookURL == "https://example.com/hook?key=abc")
        #expect(fixture.model.settings.webhook.hasURL)
        let stored = String(decoding: try MacDMJSON.encoder(pretty: false).encode(fixture.model.settings), as: UTF8.self)
        #expect(!stored.contains("key=abc"))
        fixture.model.updateSettings { $0.webhook.enabled = true }
        #expect(state.setWebhookURL("") == nil)
        #expect(!fixture.model.settings.webhook.hasURL && !fixture.model.settings.webhook.enabled)
    }

    @Test func P10_aMissingSevenZipIsSaidAndHomebrewIsNotOfferedForRar() async {
        let fixture = DesktopFixture()
        let missing = afterDownload(fixture)
        await missing.lookForExtractor()
        #expect(missing.sevenZip == .missing)
        #expect(missing.extractor == "7-Zip not found")
        missing.copyInstallCommand()
        #expect(fixture.system.copied == "brew install sevenzip")

        let present = afterDownload(fixture, tools: NoTools(found: [.sevenZip: "/opt/homebrew/bin/7zz"]))
        await present.lookForExtractor()
        #expect(present.sevenZip == .fine)

        let homebrew = afterDownload(fixture, tools: NoTools(found: [.sevenZip: "/opt/homebrew/bin/7zz"]), unpacksRar: false)
        await homebrew.lookForExtractor()
        #expect(homebrew.sevenZip == .withoutRar)
    }

    @Test func aPasswordQuestionGoesToThePresenterAndTestsNeverShowOne() async {
        let prompts = OwnerPrompts()
        #expect(await prompts.archivePassword(archiveName: "a.rar", previousWasWrong: false) == nil)
        prompts.presentPassword = { name, wrong in ArchivePasswordReply(password: name, remember: wrong) }
        #expect(await prompts.archivePassword(archiveName: "a.rar", previousWasWrong: true)
            == ArchivePasswordReply(password: "a.rar", remember: true))
    }
}

@Suite struct PowerActionTests {
    @Test func sleepAndShutDownUseTheSystemToolsAndNothingElse() async throws {
        let calls = Calls()
        let actions = LiveSystemActions(announcesDownloads: false, hooksDisabled: false) { executable, arguments in
            calls.add(([executable] + arguments).joined(separator: " | "))
            return (0, "")
        }
        try await actions.sleep()
        try await actions.shutDown()
        #expect(calls.all == [
            "/usr/bin/pmset | sleepnow",
            "/usr/bin/osascript | -e | tell application \"System Events\" to shut down",
        ])
    }

    @Test func aRefusedPermissionIsToldApart() async {
        let actions = LiveSystemActions(announcesDownloads: false, hooksDisabled: false) { _, _ in
            (1, "execution error: Not authorized to send Apple events to System Events. (-1743)")
        }
        await #expect { try await actions.shutDown() } throws: { ($0 as? JobError)?.code == "automationDenied" }
    }

    @Test func aRunWithoutSystemHooksNeverSleepsTheMac() async {
        let calls = Calls()
        let actions = LiveSystemActions(announcesDownloads: false) { executable, _ in
            calls.add(executable)
            return (0, "")
        }
        await #expect(throws: JobError.self) { try await actions.sleep() }
        await #expect(throws: JobError.self) { try await actions.shutDown() }
        #expect(calls.all.isEmpty)
    }
}

@MainActor
@Suite struct AfterAllCoordinatorTests {
    @MainActor
    private struct Wiring {
        let fixture = DesktopFixture()
        let clock = ManualClock()
        let calls = Calls()
        let coordinator: AfterAllCoordinator
        let events: AsyncStream<QueueEvent>.Continuation

        init(_ action: AfterAll) {
            var settings = MacDMModels.Settings()
            settings.afterAllDownloads = action
            let store = MemorySettingsStore(settings)
            coordinator = AfterAllCoordinator(
                controller: AfterAllController(settings: store, system: RecordingSystem(calls: calls), clock: clock),
                actions: PostActions(settings: { (try? await store.load()) ?? MacDMModels.Settings() },
                                     secrets: MemorySecretStore()),
                notifications: fixture.desktop.notifications)
            coordinator.settingWasReset = { [calls] in calls.add("reset") }
            coordinator.presentAlert = { [calls] _ in
                calls.add("alert")
                return false
            }
            let (stream, continuation) = AsyncStream<QueueEvent>.makeStream()
            events = continuation
            coordinator.start { stream }
        }

        func finishOneDownload() {
            var job = fixture.job("a.zip", .running)
            for status in [JobStatus.running, .processing, .completed] {
                job.status = status
                events.yield(.jobChanged(job))
            }
        }

        func wait(_ condition: () -> Bool, sourceLocation: SourceLocation = #_sourceLocation) async {
            for _ in 0..<1_000 {
                if condition() { return }
                try? await Task.sleep(for: .milliseconds(5))
            }
            Issue.record("Condition never became true", sourceLocation: sourceLocation)
        }
    }

    @Test func P14_theCountdownIsAnnouncedAndCancelFromTheNotificationStopsIt() async {
        let run = Wiring(.shutDown)
        run.coordinator.tell = { _ in }
        run.fixture.desktop.cancelSleep = { [weak coordinator = run.coordinator] in coordinator?.cancel() }
        run.finishOneDownload()
        await run.wait { run.coordinator.countdown != nil && run.calls.all == ["alert"] }
        #expect(run.coordinator.countdown == .init(action: .shutDown, secondsLeft: 60))
        await run.wait { run.fixture.centre.posted.contains { $0.category == .sleepCountdown } }
        #expect(run.fixture.centre.posted.last?.title == "Mac will shut down in 60 seconds")

        await run.fixture.desktop.respond(NotificationResponse(action: .cancel))
        await run.wait { run.coordinator.countdown == nil }
        await run.fixture.desktop.notifications.settle()
        #expect(run.fixture.centre.removed.contains(NotificationService.sleepID))
        #expect(run.calls.all == ["alert"])
        run.coordinator.stop()
    }

    @Test func P14_afterTheCountdownTheSettingIsResetAndTheMacSleeps() async {
        let run = Wiring(.sleep)
        run.finishOneDownload()
        for _ in 0..<60 {
            await run.wait { run.clock.sleeperCount > 0 }
            await run.clock.advance(by: .seconds(1))
        }
        await run.wait { run.calls.all.contains("sleep") }
        #expect(run.calls.all == ["alert", "reset", "sleep"])
        run.coordinator.stop()
    }
}
