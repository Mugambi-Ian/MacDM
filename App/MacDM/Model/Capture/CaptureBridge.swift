import Foundation
import MacDMModels

/// What browsers hand over, on its way to the queue and the Add sheet (spec/07 section 2).
@MainActor
final class CaptureBridge: CaptureHandling {
    private weak var model: AppModel?
    private let hub: CaptureHub

    init(model: AppModel, hub: CaptureHub) {
        self.model = model
        self.hub = hub
    }

    func submit(_ drafts: [JobDraft]) async -> [AddOutcome] {
        guard let model else {
            return drafts.map { _ in .rejected(JobError(code: "shuttingDown", message: "MacDM is quitting.")) }
        }
        // A link whose file is here already is not a new download (spec/07 section 2.2): an
        // unfinished one goes on with it, and a finished one is asked about.
        let taken = await model.takeUp(drafts)
        let rest = zip(drafts, taken).filter { $0.1 == nil }.map(\.0)
        var added = (rest.isEmpty ? [] : await model.queue.submit(rest)).makeIterator()
        var finished: [AddRequest.Finished] = []
        var outcomes: [AddOutcome] = []
        for (draft, taken) in zip(drafts, taken) {
            if let taken {
                outcomes.append(taken)
                continue
            }
            let outcome = added.next() ?? .rejected(JobError(code: "notAccepted", message: "The link was not added."))
            outcomes.append(outcome)
            switch outcome {
            case .duplicate(let id): await carryOn(id, with: draft, in: model.queue)
            // Nothing is downloaded again unasked, and the browser is told that nothing was.
            case .duplicateCompleted(let id): finished.append(AddRequest.Finished(draft: draft, job: id))
            case .added, .rejected: break
            }
        }
        // The owner has to see what became of the link.
        if taken.contains(where: { $0 != nil }) { hub.bringForward(model) }
        if !finished.isEmpty { hub.confirm(finished.map(\.draft), finished: finished, in: model) }
        return outcomes
    }

    /// The browser gives up its own copy because this job has the file, so the job has to run. A
    /// failed one gets the browser's newer cookies: an expired session is a common reason to fail.
    private func carryOn(_ id: Job.ID, with draft: JobDraft, in queue: any QueueFacade) async {
        guard let job = await queue.allJobs().first(where: { $0.id == id }),
              job.status == .paused || job.status == .failed else { return }
        if draft.secrets.cookie != nil, !job.request.hasAuthorization { await queue.update(id, .secrets(draft.secrets)) }
        await queue.resume([id])
    }

    func confirm(_ drafts: [JobDraft]) async {
        guard let model else { return }
        hub.confirm(drafts, in: model)
    }

    func captureStatus() async -> CaptureStatus {
        let summary = model?.summary ?? QueueSummary()
        return CaptureStatus(running: summary.running, queued: summary.queued, bytesPerSecond: summary.totalBytesPerSecond)
    }

    func activeJobs(limit: Int) async -> [CaptureJob] {
        guard let model else { return [] }
        // `model.order` follows a moment after the jobs do.
        let rows = model.boxes.values.map(\.row).filter { SidebarItem.active.contains($0.job) }
            .sorted { TableSort.startsBefore($0.job, $1.job) }
        return rows.prefix(max(limit, 0)).map { row in
            CaptureJob(id: row.id, name: row.job.name, fraction: row.fraction, bytesPerSecond: row.speed ?? 0,
                       status: row.job.status)
        }
    }

    func pauseJob(_ id: Job.ID) async -> Bool {
        guard let model, model.boxes[id] != nil else { return false }
        await model.queue.pause([id])
        return true
    }

    func resumeJob(_ id: Job.ID) async -> Bool {
        guard let model, model.boxes[id] != nil else { return false }
        await model.queue.resume([id])
        return true
    }

    func captureSettings() async -> Settings { model?.settings ?? Settings() }

    func withdraw(_ id: Job.ID) async -> Bool { await model?.queue.withdraw(id) ?? false }
}
