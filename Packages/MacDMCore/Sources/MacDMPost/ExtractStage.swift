import MacDMModels

/// Stage 4, spec/09 section 5. Built by WP22; until then the stage is always skipped.
struct ExtractStage: PipelineStage {
    let stage = PostStage.extracting

    func isNeeded(_ context: PostContext) -> Bool { false }

    func run(_ context: inout PostContext) async throws {}
}
