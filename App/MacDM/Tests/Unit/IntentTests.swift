import Foundation
import MacDMModels
import Testing
@testable import MacDM

@MainActor
struct IntentTests {
    private func started() async -> (Fixture, IntentActions) {
        let fixture = Fixture()
        await fixture.model.start()
        return (fixture, IntentActions(model: fixture.model))
    }

    private let link = URL(string: "https://a.example.com/x.zip")!

    @Test func C16_addDownloadReturnsIdAndName() async throws {
        let (fixture, actions) = await started()
        let added = try await actions.add(link)
        let job = try #require(await fixture.queue.allJobs().first)
        #expect(added == IntentActions.Added(id: job.id, name: "x.zip"))
        #expect(job.origin == .shortcut)
        #expect(job.status == .running)

        let again = try await actions.add(link)
        #expect(again == IntentActions.Added(id: job.id, name: "x.zip", existing: true))
        #expect(await fixture.queue.allJobs().count == 1)
    }

    @Test func addTakesAFolderAndCanStartPaused() async throws {
        let (fixture, actions) = await started()
        let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        _ = try await actions.add(link, folder: folder, startPaused: true)
        let job = try #require(await fixture.queue.allJobs().first)
        #expect(job.status == .paused)
        #expect(job.destinationDirectory + "/" == folder.standardizedFileURL.path(percentEncoded: false))
    }

    @Test(arguments: ["file:///etc/passwd", "javascript:alert(1)", "https://u:p@a.example.com/x", "ftp://a.example.com/x"])
    func addRefusesWhatTheSchemeRefuses(_ text: String) async throws {
        let (fixture, actions) = await started()
        let url = try #require(URL(string: text))
        await #expect(throws: IntentActions.Failure.invalidLink) { _ = try await actions.add(url) }
        #expect(await fixture.queue.allJobs().isEmpty)
    }

    @Test func addRefusesAMissingFolderAndReportsARefusal() async {
        let (_, actions) = await started()
        await #expect(throws: IntentActions.Failure.invalidFolder) {
            _ = try await actions.add(link, folder: URL(filePath: "/nonexistent/macdm-tests"))
        }
        // The simulated queue takes no magnet links.
        let magnet = URL(string: "magnet:?xt=urn:btih:0123456789abcdef")!
        await #expect(throws: IntentActions.Failure.self) { _ = try await actions.add(magnet) }
    }

    @Test func pauseResumeAndListActive() async throws {
        let (fixture, actions) = await started()
        _ = try await actions.add(link)
        await fixture.queue.tick(.seconds(1))
        fixture.time.advance(.seconds(1))
        await fixture.eventually { (fixture.model.boxes.values.first?.row.received ?? 0) > 0 }
        let active = await actions.activeDownloads()
        #expect(active.map(\.name) == ["x.zip"])
        #expect((active.first?.fraction ?? 0) > 0)
        #expect((active.first?.bytesPerSecond ?? 0) > 0)

        await actions.pauseAll()
        #expect(await actions.activeDownloads().isEmpty)
        #expect(await fixture.queue.allJobs().map(\.status) == [.paused])
        await actions.resumeAll()
        #expect(await actions.activeDownloads().count == 1)
    }
}
