import MacDMModels

/// Stage 6, spec/09 section 7. A job is still `processing` while its pipeline runs, so "all downloads
/// finished" cannot be true from in here: `AfterAllController` decides it from the queue's events.
struct AfterAllStage: PipelineStage {
    let stage = PostStage.afterAll

    func isNeeded(_ context: PostContext) -> Bool { false }

    func run(_ context: inout PostContext) async throws {}
}
