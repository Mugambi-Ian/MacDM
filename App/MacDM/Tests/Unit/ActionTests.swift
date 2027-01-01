import Foundation
import MacDMModels
import Testing
@testable import MacDM

@MainActor
struct ActionTests {
    /// The menu bar and the context menu are one view, so this covers both.
    @Test(arguments: JobStatus.allCases)
    func U2_enabledStateForEachStatus(_ status: JobStatus) {
        let fixture = Fixture()
        let items = [ActionItem(fixture.job("a.zip", status))]
        let enabled = Set(JobAction.allCases.filter { $0.isEnabled(for: items) })
        var expected: Set<JobAction> = [.showInFinder, .copyLink, .getInfo, .priority, .moveTop, .moveBottom,
                                        .category, .remove]
        // A file that is being put in its place keeps its name and its folder.
        if status != .processing { expected.formUnion([.rename, .setLocation]) }
        let unfinished: Set<JobAction> = [.updateLink, .addMirror, .speedLimit, .connections]
        switch status {
        case .queued: expected.formUnion(unfinished.union([.pause, .startNow]))
        case .running: expected.formUnion(unfinished.union([.pause]))
        case .paused: expected.formUnion(unfinished.union([.resume, .startNow]))
        case .waiting: expected.formUnion(unfinished.union([.pause, .startNow]))
        case .failed: expected.formUnion(unfinished.union([.resume, .startNow, .retry, .downloadAgain]))
        case .processing: break
        case .completed: expected.formUnion([.open, .quickLook, .copyPath, .removeAndDelete, .downloadAgain, .verify, .extract, .extractTo])
        }
        #expect(enabled == expected)
    }

    @Test func nothingIsEnabledWithoutASelection() {
        #expect(JobAction.allCases.allSatisfy { !$0.isEnabled(for: []) })
    }

    @Test func activationOpensCompletedFilesAndShowsDetailsOtherwise() {
        let fixture = Fixture()
        let done = fixture.job("a.zip", index: 1)
        let paused = fixture.job("b.zip", .paused, index: 2)
        fixture.show([done, paused])
        fixture.model.activate([paused.id])
        #expect(fixture.model.detailsID == paused.id)
        fixture.model.detailsID = nil
        fixture.model.activate([done.id])
        // The file does not exist, so the owner is told instead.
        #expect(fixture.model.detailsID == nil)
        #expect(fixture.model.alert != nil)
        fixture.model.preview([done.id])
        #expect(fixture.model.quickLookURL == URL(filePath: done.finalPath!))
    }

    @Test func copyingLinksAndPaths() {
        let fixture = Fixture()
        let jobs = [fixture.job("a.zip", index: 1), fixture.job("b.zip", .paused, index: 2)]
        fixture.show(jobs)
        fixture.model.perform(.copyLink, on: Set(jobs.map(\.id)))
        #expect(fixture.system.copied == "https://files.example.com/a.zip\nhttps://files.example.com/b.zip")
        fixture.model.perform(.copyPath, on: Set(jobs.map(\.id)))
        #expect(fixture.system.copied == "/nonexistent/macdm-tests/a.zip")
    }
}
