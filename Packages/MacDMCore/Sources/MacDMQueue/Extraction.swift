import MacDMModels

extension QueueController {
    /// The outcome of "Extract", of a set that another download completed, or what is left once the
    /// owner has dismissed what the row says. Also while the job is being finished.
    public func setExtraction(_ id: Job.ID, _ result: ExtractionResult?) async {
        guard !isShutDown, let job = jobs[id], job.status == .completed || job.status == .processing,
              job.extraction != result else { return }
        change(id) { $0.extraction = result }
        await settle()
    }

    /// "Extract" has begun again: what the last attempt said no longer holds, neither in the row nor
    /// among the warnings.
    public func extractionStarted(_ id: Job.ID) async {
        guard !isShutDown, let job = jobs[id], job.status == .completed, let old = job.extraction?.problem else { return }
        change(id) {
            $0.warnings.removeAll { $0 == old }
            $0.extraction = $0.extraction?.folder == nil ? nil : ExtractionResult(folder: $0.extraction?.folder, problem: nil)
        }
        await settle()
    }
}
