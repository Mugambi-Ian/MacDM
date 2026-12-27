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
}
