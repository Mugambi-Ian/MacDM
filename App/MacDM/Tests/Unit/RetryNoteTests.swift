import Foundation
import MacDMModels
import Testing
@testable import MacDM

/// What the row of a download says while it waits to be tried again (spec/05 section 3).
@MainActor
struct RetryNoteTests {
    @Test func theRowSaysWhyAndWhen() {
        let fixture = Fixture()
        var job = fixture.job("a.iso", .waiting)
        job.lastError = EngineError.network(code: -1001, host: "files.example.com").jobError()
        let date = Date.now.addingTimeInterval(60)
        let note = RetryNote(attempt: 3, limit: 15, date: date)
        let row = JobRow(job: job, activity: JobActivity(waitReason: .retry, retry: note))
        let text = row.statusNote ?? ""
        #expect(text.hasPrefix("The connection to the server failed. Trying again at "))
        #expect(text.hasSuffix(", attempt 3 of 15."))
        #expect(!row.canStartAnyway)

        // Without the note, as on a queue that does not say more.
        #expect(JobRow(job: job, activity: JobActivity(waitReason: .retry)).statusNote
            == "The connection to the server failed. Trying again soon.")
        // It counts as queued, not as failed.
        #expect(SidebarItem.queued.contains(job) && !SidebarItem.failed.contains(job))
    }

    @Test func theStallNoLongerPromisesWhatTheRowSays() {
        #expect(EngineError.stalled.message() == "No data received for 2 minutes.")
    }
}
