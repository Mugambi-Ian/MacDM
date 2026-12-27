import MacDMModels

/// Stage 6, spec/09 section 7. Built by WP23; until then the stage is always skipped.
struct AfterAllStage: PipelineStage {
    let stage = PostStage.afterAll

    func isNeeded(_ context: PostContext) -> Bool { false }

    func run(_ context: inout PostContext) async throws {}
}
