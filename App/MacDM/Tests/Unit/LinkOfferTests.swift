import Foundation
import MacDMModels
import Testing
@testable import MacDM

/// A link whose file is among the downloads already, under another link (spec/07 section 2.2): an
/// unfinished download goes on with the new link, and a finished one is asked about.
@MainActor
struct LinkOfferTests {
    private let fixture = DesktopFixture()
    private var model: AppModel { fixture.model }
    private var queue: SpyQueue { fixture.queue }

    private func old(_ name: String = "disc.part02.rar", _ status: JobStatus = .failed, received: Int64 = 710,
                     folder: String = "/nonexistent/macdm-tests/roms") -> Job {
        Job(name: name, sources: [Source(url: URL(string: "https://dl.example.com/\(name)?token=old")!)],
            destinationDirectory: folder, totalBytes: 1_000, receivedBytes: status == .completed ? 1_000 : received,
            status: status, lastError: status == .failed ? EngineError.linkExpired(host: "dl.example.com").jobError() : nil)
    }

    private func fresh(_ name: String = "disc.part02.rar", cookie: String? = "session=1") -> JobDraft {
        JobDraft(url: URL(string: "https://example.com/fresh/\(name)")!, origin: .browser(name: "Chrome"),
                 expectedSize: 1_000, secrets: JobSecrets(cookie: cookie))
    }

    private func bridge() -> CaptureBridge { CaptureBridge(model: model, hub: CaptureHub(bringForward: {})) }

    private func eventually(_ condition: () -> Bool, sourceLocation: SourceLocation = #_sourceLocation) async {
        for _ in 0..<500 {
            if condition() { return }
            try? await Task.sleep(for: .milliseconds(10))
        }
        Issue.record("Condition not met in time", sourceLocation: sourceLocation)
    }

    // MARK: An unfinished download

    @Test(arguments: [JobStatus.failed, .paused]) func aNewLinkGoesOnWithTheDownloadThatHasTheFile(status: JobStatus) async {
        let job = old("disc.part02.rar", status)
        await queue.hold([job])
        let other = fresh("other.zip")

        let outcomes = await bridge().submit([fresh(), other])

        // The browser gives its own download up: MacDM has the file.
        #expect(outcomes.first == .duplicate(existing: job.id))
        #expect(outcomes.last?.addedID != nil)
        // Nothing of it is added, and nothing is asked.
        #expect(await queue.submitted == [[other]])
        #expect(model.linkOffer == nil)
        #expect(model.alert == nil)
        #expect(await queue.linkUpdates == [SpyQueue.LinkUpdate(job: job.id, url: fresh().url,
                                                                 secrets: JobSecrets(cookie: "session=1"))])
        #expect(await queue.calls == ["updateLink", "resume", "submit"])
        #expect(await queue.resumed == [job.id])
        #expect(await queue.removed.isEmpty)
        #expect(model.selection == [job.id])
    }

    @Test func oneThatWaitsItsTurnGetsTheLinkAndKeepsItsPlace() async {
        let job = old("disc.part02.rar", .queued, received: 0)
        await queue.hold([job])
        #expect(await bridge().submit([fresh()]) == [.duplicate(existing: job.id)])
        #expect(await queue.calls == ["updateLink"])
    }

    @Test func oneThatRunsIsLeftAlone() async {
        let job = old("disc.part02.rar", .running)
        await queue.hold([job])
        #expect(await bridge().submit([fresh()]) == [.duplicate(existing: job.id)])
        #expect(await queue.calls.isEmpty)
        #expect(model.selection == [job.id])
    }

    @Test func aLinkWithoutACookieLeavesTheSavedOne() async {
        await queue.hold([old()])
        _ = await bridge().submit([fresh(cookie: nil)])
        #expect(await queue.linkUpdates.first?.secrets == nil)
    }

    @Test func theWindowComesForward() async {
        final class Front { var count = 0 }
        let front = Front()
        await queue.hold([old()])
        let bridge = CaptureBridge(model: model, hub: CaptureHub(bringForward: { front.count += 1 }))
        _ = await bridge.submit([fresh("other.zip")])
        #expect(front.count == 0)
        _ = await bridge.submit([fresh()])
        #expect(front.count == 1)
    }

    @Test func anotherFileOfTheSameNameBecomesADownloadOfItsOwn() async {
        let job = old()
        await queue.hold([job])
        await queue.refuseLinks(with: .sourceMismatch)

        let outcomes = await bridge().submit([fresh()])

        #expect(outcomes.first?.addedID != nil)
        #expect(await queue.resumed.isEmpty)
        #expect(await queue.removed.isEmpty)
        #expect(await queue.submitted.first?.first?.url == fresh().url)
        #expect(model.alert?.title == "The new link is for a different file")
        #expect(model.alert?.detail.contains("keeps its progress") == true)
    }

    @Test func aLinkThatCannotBeCheckedChangesNothingAndAddsNothing() async {
        let job = old()
        await queue.hold([job])
        await queue.refuseLinks(with: .jobAlreadyRunning)
        #expect(await bridge().submit([fresh()]) == [.duplicate(existing: job.id)])
        #expect(await queue.calls == ["updateLink"])
        #expect(model.alert?.title == "The link could not be updated")
    }

    @Test func anotherSizeIsANewDownload() async {
        await queue.hold([old()])
        var bigger = fresh()
        bigger.expectedSize = 2_000
        #expect(await bridge().submit([bigger]).first?.addedID != nil)
        #expect(await queue.calls == ["submit"])
        #expect(model.linkOffer == nil)
    }

    // MARK: A finished download

    @Test func aNewLinkForAFinishedFileIsAskedAbout() async throws {
        let job = old("disc.part02.rar", .completed)
        await queue.hold([job])

        let outcomes = await bridge().submit([fresh()])

        #expect(outcomes == [.duplicateCompleted(existing: job.id)])
        #expect(await queue.calls.isEmpty)
        let offer = try #require(model.linkOffer)
        #expect(offer.job == job.id)
        #expect(offer.title == "“disc.part02.rar” is already downloaded")
        // Not the sheet that a link the list knows gets.
        #expect(model.addRequest == nil)
    }

    @Test func startOverDownloadsItAgainWhereItWas() async throws {
        let job = old("disc.part02.rar", .completed)
        await queue.hold([job])
        _ = await bridge().submit([fresh()])

        await model.startOver(try #require(model.linkOffer))

        #expect(await queue.calls == ["submit"])
        // The file there is stays.
        #expect(await queue.removed.isEmpty)
        let again = try #require(await queue.submitted.last?.first)
        #expect(again.url == fresh().url)
        #expect(again.destinationDirectory == "/nonexistent/macdm-tests/roms")
        #expect(again.allowDuplicate)
        #expect(model.linkOffer == nil)
    }

    @Test func startOverInTheUsualFolderKeepsTheSorting() async throws {
        await queue.hold([old("disc.part02.rar", .completed, folder: "/nonexistent/macdm-tests")])
        _ = await bridge().submit([fresh()])
        await model.startOver(try #require(model.linkOffer))
        #expect(await queue.submitted.last?.first?.destinationDirectory == nil)
    }

    @Test func cancelChangesNothing() async throws {
        await queue.hold([old("disc.part02.rar", .completed)])
        _ = await bridge().submit([fresh()])
        model.dismiss(try #require(model.linkOffer))
        #expect(model.linkOffer == nil)
        #expect(await queue.calls.isEmpty)
    }

    @Test func aFinishedFileThatIsGoneIsDownloadedWithoutAQuestion() async {
        var job = old("disc.part02.rar", .completed)
        job.finalPath = "/nonexistent/macdm-tests/roms/disc.part02.rar"
        await queue.hold([job])
        model.handle(.jobChanged(job))
        fixture.system.gone = ["/nonexistent/macdm-tests/roms/disc.part02.rar"]
        await model.checkFiles()
        #expect(model.deleted == [job.id])
        #expect(await bridge().submit([fresh()]).first?.addedID != nil)
        #expect(model.linkOffer == nil)
    }

    @Test func everyFinishedFileIsAskedAboutInTurn() async throws {
        let second = old("disc.part03.rar", .completed)
        await queue.hold([old("disc.part02.rar", .completed), second])
        let outcomes = await bridge().submit([fresh(), fresh("disc.part03.rar")])
        #expect(outcomes.allSatisfy { if case .duplicateCompleted = $0 { true } else { false } })
        let first = try #require(model.linkOffer)
        #expect(first.name == "disc.part02.rar")

        await model.startOver(first)
        await eventually { model.linkOffer != nil }
        #expect(model.linkOffer?.job == second.id)
        model.dismiss(try #require(model.linkOffer))
        try? await Task.sleep(for: AppModel.offerGap * 2)
        #expect(model.linkOffer == nil)
        #expect(await queue.calls == ["submit"])
    }

    @Test func aNewerLinkForTheSameFileTakesThePlaceOfTheOlder() async throws {
        await queue.hold([old("disc.part02.rar", .completed)])
        _ = await bridge().submit([fresh()])
        var newer = fresh()
        newer.url = URL(string: "https://example.com/newer/disc.part02.rar")!
        _ = await bridge().submit([newer])
        await model.startOver(try #require(model.linkOffer))
        #expect(await queue.submitted.map { $0.map(\.url) } == [[newer.url]])
        try? await Task.sleep(for: AppModel.offerGap * 2)
        #expect(model.linkOffer == nil)
    }

    // MARK: The Add sheet

    @Test func theAddSheetGoesOnWithAnUnfinishedDownloadToo() async throws {
        let job = old("disc.part02.rar", .paused)
        await queue.hold([job])
        model.showAddSheet()
        let form = AddForm(request: try #require(model.addRequest), defaultDirectory: "/nonexistent/macdm-tests")
        #expect(await model.add([fresh()], from: form))
        #expect(await queue.calls == ["updateLink", "resume"])
    }

    @Test func theAddSheetAsksAboutAFinishedFileOnceItHasGone() async throws {
        let job = old("disc.part02.rar", .completed)
        await queue.hold([job])
        model.showAddSheet()
        let form = AddForm(request: try #require(model.addRequest), defaultDirectory: "/nonexistent/macdm-tests")

        #expect(await model.add([fresh()], from: form))

        #expect(await queue.submitted.isEmpty)
        #expect(model.linkOffer == nil)
        model.addRequest = nil
        await eventually { model.linkOffer != nil }
        #expect(model.linkOffer?.job == job.id)
    }
}
