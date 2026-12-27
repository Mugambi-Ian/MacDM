import MacDMModels

/// Stage 5, spec/09 section 6. Built by WP23; until then the stage is always skipped.
struct ActionsStage: PipelineStage {
    let stage = PostStage.actions

    func isNeeded(_ context: PostContext) -> Bool { false }

    func run(_ context: inout PostContext) async throws {}
}
