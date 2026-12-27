import Foundation
import MacDMModels
import Testing
@testable import MacDM

@MainActor
struct NotificationTests {
    /// Takes each job from running to the given end.
    private func finish(_ fixture: DesktopFixture, _ names: [String], _ status: JobStatus = .completed,
                        error: EngineError? = nil) -> [Job] {
        let running = names.map { fixture.job($0, .running) }
        for job in running { fixture.model.handle(.jobChanged(job)) }
        return running.map { job in
            let done = fixture.job(job.name, status, id: job.id, error: error)
            fixture.model.handle(.jobChanged(done))
            return done
        }
    }

    @Test func N6_fiveCompletionsInFiveSecondsMakeOneNotification() async {
        let fixture = DesktopFixture { $0.notifyWhenAllDone = false }
        let names = (1...5).map { "\($0).zip" }
        let running = names.map { fixture.job($0, .running) }
        for job in running { fixture.model.handle(.jobChanged(job)) }
        for job in running {
            fixture.model.handle(.jobChanged(fixture.job(job.name, .completed, id: job.id)))
            await fixture.time.advance(.milliseconds(900))
        }
        #expect(await fixture.posted().isEmpty)
        await fixture.time.advance(.seconds(1))
        let posted = await fixture.posted()
        #expect(posted.map(\.title) == ["5 downloads complete"])
        #expect(posted.first?.category == .showInApp)
    }

    @Test func threeCompletionsAreToldSeparately() async {
        let fixture = DesktopFixture { $0.notifyWhenAllDone = false }
        let jobs = finish(fixture, ["a.zip", "b.zip", "c.zip"])
        await fixture.time.advance(.seconds(5))
        let posted = await fixture.posted()
        #expect(posted.map(\.title) == Array(repeating: "Download Complete", count: 3))
        #expect(posted.map(\.identifier) == jobs.map(\.id.uuidString))
        #expect(posted.first?.category.actions == [.showInFinder, .open])
        #expect(posted.first?.body.hasPrefix("a.zip\n") == true)
        #expect(posted.first?.sound == false)
    }

    @Test func allFinishedFollowsTheCompletions() async {
        let fixture = DesktopFixture { $0.playSound = true }
        _ = finish(fixture, ["a.zip", "b.zip"])
        await fixture.time.advance(.seconds(5))
        let posted = await fixture.posted()
        #expect(posted.map(\.title) == ["Download Complete", "Download Complete", "All Downloads Finished"])
        #expect(posted.last?.body.hasPrefix("2 downloads, ") == true)
        #expect(!posted.contains { !$0.sound })
    }

    @Test func pausingTheLastDownloadIsNotAllFinished() async {
        let fixture = DesktopFixture()
        let first = fixture.job("a.zip", .running)
        let second = fixture.job("b.zip", .running)
        fixture.model.handle(.jobChanged(first))
        fixture.model.handle(.jobChanged(second))
        fixture.model.handle(.jobChanged(fixture.job("a.zip", .completed, id: first.id)))
        fixture.model.handle(.jobChanged(fixture.job("b.zip", .paused, id: second.id)))
        await fixture.time.advance(.seconds(5))
        #expect(await fixture.posted().map(\.title) == ["Download Complete"])
    }

    @Test func jobsSeenForTheFirstTimeAreNotNews() async {
        let fixture = DesktopFixture()
        fixture.model.handle(.jobChanged(fixture.job("a.zip", .completed)))
        fixture.model.handle(.jobChanged(fixture.job("b.zip", .failed, error: .invalidURL)))
        await fixture.time.advance(.seconds(5))
        #expect(await fixture.posted().isEmpty)
    }

    @Test func nothingButFailuresWhileTheMainWindowIsKey() async {
        let fixture = DesktopFixture()
        fixture.desktop.mainWindowIsKey = { true }
        _ = finish(fixture, ["a.zip"])
        await fixture.watch()
        await fixture.copyAndPoll("https://files.example.com/new.zip")
        _ = finish(fixture, ["b.zip"], .failed, error: .invalidURL)
        await fixture.time.advance(.seconds(5))
        #expect(await fixture.posted().map(\.title) == ["Download Failed"])
        #expect(fixture.desktop.offer != nil)
    }

    @Test func theSettingsSwitchEventsOff() async {
        let fixture = DesktopFixture {
            $0.notifyOnComplete = false
            $0.notifyOnFailure = false
            $0.notifyWhenAllDone = false
        }
        _ = finish(fixture, ["a.zip"])
        _ = finish(fixture, ["b.zip"], .failed, error: .invalidURL)
        await fixture.time.advance(.seconds(5))
        #expect(await fixture.posted().isEmpty)
    }

    @Test func anExpiredLinkIsAlwaysToldAndCarriesNoQuery() async throws {
        let fixture = DesktopFixture { $0.notifyOnFailure = false }
        _ = finish(fixture, ["a.zip"], .failed, error: .linkExpired(host: "files.example.com"))
        let message = try #require(await fixture.posted().first)
        #expect(message.title == "Link Expired")
        #expect(message.body == "a.zip. Choose Update Link.")
        #expect(message.category.actions == [.showInApp])
    }

    @Test func anArchiveThatWasNotExtractedIsToldAsAFailure() async {
        let fixture = DesktopFixture()
        fixture.desktop.mainWindowIsKey = { true }
        let id = UUID()
        fixture.desktop.notifications.extractionFailed("“a.rar” is damaged and was not extracted.", setID: "set", jobID: id)
        let posted = await fixture.posted()
        #expect(posted.map(\.title) == ["Archive Not Extracted"] && posted.first?.body == "“a.rar” is damaged and was not extracted.")
        #expect(posted.first?.jobID == id && posted.first?.category == .showInApp)

        let quiet = DesktopFixture { $0.notifyOnFailure = false }
        quiet.desktop.notifications.extractionFailed("x", setID: "set", jobID: id)
        #expect(await quiet.posted().isEmpty)
    }

    @Test func onlyHostsAppearInNotifications() async {
        #expect(NotificationService.hostsOnly("No reply from https://example.com/a?token=s3cret today")
            == "No reply from example.com today")
        let fixture = DesktopFixture()
        await fixture.watch()
        await fixture.copyAndPoll("https://files.example.com/a.zip?token=s3cret")
        let posted = await fixture.posted()
        #expect(posted.first?.body == "files.example.com")
        #expect(posted.first?.title == "Download a.zip?")
        #expect(posted.first?.category.actions == [.download, .ignore])
    }

    @Test func permissionIsAskedOnFirstUseOnlyAndNeverAgainOnceDenied() async {
        let fixture = DesktopFixture { $0.notifyWhenAllDone = false }
        fixture.centre.status = .notDetermined
        fixture.centre.grants = false
        #expect(fixture.centre.requests == 0)
        _ = finish(fixture, ["a.zip", "b.zip"], .failed, error: .invalidURL)
        #expect(await fixture.posted().isEmpty)
        _ = finish(fixture, ["c.zip"], .failed, error: .invalidURL)
        #expect(await fixture.posted().isEmpty)
        #expect(fixture.centre.requests == 1)
        await fixture.desktop.refreshNotificationAuthorization()
        #expect(fixture.desktop.notificationsDenied)
    }

    @Test func theLaterStagesHaveTheirEvents() async {
        let fixture = DesktopFixture()
        fixture.desktop.notifications.extracted(folder: "/nonexistent/macdm-tests/Set", setID: "abc")
        fixture.desktop.notifications.sleepCountdown()
        let posted = await fixture.posted()
        #expect(posted.map(\.title) == ["Extracted", "Mac will sleep in 60 seconds"])
        #expect(posted.map(\.category.actions) == [[.showInFinder], [.cancel]])
    }

    // MARK: Actions, with no window in existence

    @Test func N7_actionsWorkWithTheMainWindowClosed() async {
        let fixture = DesktopFixture()
        var opened = 0
        fixture.desktop.openWindow = { opened += 1 }
        var cancelled = false
        fixture.desktop.cancelSleep = { cancelled = true }
        let done = fixture.job("a.zip", .completed)
        let failed = fixture.job("b.zip", .failed, error: .invalidURL)
        fixture.model.handle(.jobChanged(done))
        fixture.model.handle(.jobChanged(failed))
        fixture.model.rebuild()
        let path = "/nonexistent/macdm-tests/a.zip"

        await fixture.desktop.respond(NotificationResponse(action: .showInFinder, jobID: done.id, path: path))
        #expect(fixture.system.revealed.map { $0.path(percentEncoded: false) } == [path])
        await fixture.desktop.respond(NotificationResponse(action: .open, jobID: done.id, path: path))
        #expect(fixture.system.opened.map { $0.path(percentEncoded: false) } == [path])
        await fixture.desktop.respond(NotificationResponse(action: .retry, jobID: failed.id))
        for _ in 0..<100 where await fixture.queue.resumed.isEmpty { await Task.yield() }
        #expect(await fixture.queue.resumed == [failed.id])
        await fixture.desktop.respond(NotificationResponse(action: .cancel))
        #expect(cancelled)
        #expect(opened == 0)

        await fixture.desktop.respond(NotificationResponse(action: nil, jobID: done.id))
        #expect(opened == 1)
        #expect(fixture.model.selection == [done.id])
        await fixture.desktop.respond(NotificationResponse(action: .showInApp, jobID: failed.id))
        #expect(opened == 2)
        #expect(fixture.model.selection == [failed.id])

        await fixture.watch()
        await fixture.copyAndPoll("https://files.example.com/c.zip")
        await fixture.desktop.respond(NotificationResponse(action: .download,
                                                           offerID: fixture.desktop.offer?.offer.id))
        #expect(await fixture.queue.submitted.count == 1)
        await fixture.copyAndPoll("https://files.example.com/d.zip")
        await fixture.desktop.respond(NotificationResponse(action: .ignore,
                                                           offerID: fixture.desktop.offer?.offer.id))
        #expect(fixture.desktop.offer == nil)
        #expect(await fixture.queue.submitted.count == 1)
    }
}
