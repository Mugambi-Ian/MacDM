import Foundation
import Testing
@testable import MacDMModels

/// A link whose file is among the downloads already, under another link (spec/07 section 2.2).
struct LinkMatchTests {
    private func job(_ name: String = "disc.part02.rar", _ status: JobStatus = .failed, received: Int64 = 700,
                     total: Int64? = 1_000, kind: JobKind = .http) -> Job {
        Job(kind: kind, name: name, sources: [Source(url: URL(string: "https://old.example.com/t0ken/\(name)")!)],
            destinationDirectory: "/tmp", totalBytes: total, receivedBytes: received, status: status)
    }

    private func draft(_ path: String = "disc.part02.rar", name: String? = nil, size: Int64? = nil) -> JobDraft {
        JobDraft(url: URL(string: "https://new.example.com/fresh/\(path)")!, origin: .browser(name: "Chrome"),
                 name: name, expectedSize: size)
    }

    @Test func theSameNameIsTheSameDownload() {
        let old = job()
        #expect(draft().unfinishedJob(among: [job("other.rar"), old])?.id == old.id)
        #expect(draft("DISC.PART02.RAR").unfinishedJob(among: [old])?.id == old.id)
        #expect(draft("x", name: "disc.part02.rar").unfinishedJob(among: [old])?.id == old.id)
        // As the address spells it.
        #expect(draft("%5Bsite%5D-disc.rar").unfinishedJob(among: [job("[site]-disc.rar")]) != nil)
    }

    @Test func anotherSizeIsAnotherFile() {
        #expect(draft(size: 1_000).unfinishedJob(among: [job()]) != nil)
        #expect(draft(size: 999).unfinishedJob(among: [job()]) == nil)
        #expect(draft(size: 999).unfinishedJob(among: [job(total: nil)]) != nil)
        #expect(draft(size: -1).unfinishedJob(among: [job()]) != nil)
    }

    @Test(arguments: JobStatus.allCases) func finishedAndUnfinishedAreToldApart(status: JobStatus) {
        let unfinished = draft().unfinishedJob(among: [job(status: status)]) != nil
        let finished = draft().finishedJob(among: [job(status: status)]) != nil
        #expect(unfinished == ![.completed, .processing].contains(status))
        #expect(finished == (status == .completed))
        // One that has not begun is the same download all the same.
        #expect((draft().unfinishedJob(among: [job(status: status, received: 0)]) != nil) == unfinished)
    }

    @Test func aFinishedFileIsFoundByNameAndSize() {
        let done = job("disc.part02.rar", .completed, received: 1_000)
        #expect(draft().finishedJob(among: [done])?.id == done.id)
        #expect(draft(size: 1_000).finishedJob(among: [done])?.id == done.id)
        #expect(draft(size: 999).finishedJob(among: [done]) == nil)
        #expect(draft("other.rar").finishedJob(among: [done]) == nil)
        var later = job("disc.part02.rar", .completed, received: 1_000)
        later.completedAt = Date(timeIntervalSince1970: 2_000)
        var earlier = done
        earlier.completedAt = Date(timeIntervalSince1970: 1_000)
        #expect(draft().finishedJob(among: [earlier, later])?.id == later.id)
    }

    private func job(status: JobStatus, received: Int64 = 700) -> Job { job("disc.part02.rar", status, received: received) }

    @Test func otherKindsOfDownloadAreLeftAlone() {
        #expect(draft().unfinishedJob(among: [job(kind: .torrent)]) == nil)
        var again = draft()
        again.allowDuplicate = true
        #expect(again.unfinishedJob(among: [job()]) == nil)
        var torrent = draft()
        torrent.kind = .torrent
        #expect(torrent.unfinishedJob(among: [job()]) == nil)
        #expect(again.finishedJob(among: [job("disc.part02.rar", .completed)]) == nil)
        #expect(JobDraft(url: URL(string: "https://new.example.com/")!, origin: .manual).unfinishedJob(among: [job("")]) == nil)
    }

    @Test func ofSeveralTheFailedOneThenTheFurthest() {
        let failed = job(received: 100)
        let paused = job("disc.part02.rar", .paused, received: 900)
        let further = job("disc.part02.rar", .paused, received: 950)
        #expect(draft().unfinishedJob(among: [paused, failed, further])?.id == failed.id)
        #expect(draft().unfinishedJob(among: [paused, further])?.id == further.id)
    }

    @Test func whatTheBrowserGaveIsFoundInTheHeadersToo() {
        var given = draft()
        given.request.headers = [HTTPHeader(name: "Cookie", value: "a=1"), HTTPHeader(name: "X-Other", value: "x")]
        #expect(given.givenSecrets == JobSecrets(cookie: "a=1"))
        given.secrets = JobSecrets(cookie: "b=2", authorization: "Basic eA==")
        #expect(given.givenSecrets == JobSecrets(cookie: "b=2", authorization: "Basic eA=="))
    }
}
