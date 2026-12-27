import MacDMModels

/// Stage 1, spec/09 section 2. Built by WP21; until then the stage is always skipped.
struct ChecksumStage: PipelineStage {
    let stage = PostStage.verifying

    func isNeeded(_ context: PostContext) -> Bool { false }

    func run(_ context: inout PostContext) async throws {}
}
