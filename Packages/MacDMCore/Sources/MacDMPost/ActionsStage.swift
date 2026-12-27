import Foundation
import MacDMModels

/// Stage 5, spec/09 section 6. The download is complete and in place, so a problem is a warning.
struct ActionsStage: PipelineStage {
    let stage = PostStage.actions

    private static func afterEach(_ context: PostContext) -> AfterEach {
        context.job.postActions?.afterEach ?? context.settings.afterEachDownload
    }

    func isNeeded(_ context: PostContext) -> Bool {
        guard context.job.finalPath != nil else { return false }
        return Self.afterEach(context) != .none
            || PostActions.wantsCommand(context.settings, context.job)
            || PostActions.wantsWebhook(context.settings, context.job)
    }

    func run(_ context: inout PostContext) async throws {
        guard let finalPath = context.job.finalPath else { return }
        // After an extraction the folder is the result; the archive may be in the Trash by now.
        let target = context.extractedFolder ?? URL(filePath: finalPath, directoryHint: .notDirectory)
        let path = target.path(percentEncoded: false).trimmingSuffix("/")

        switch Self.afterEach(context) {
        case .none: break
        case .reveal: await context.environment.system.reveal([target])
        case .open:
            if OpenPolicy.mayOpen(URL(filePath: path)) {
                await context.environment.system.open(target)
            } else {
                await context.environment.system.reveal([target])
            }
        }

        let actions = context.services.actions(context)
        if PostActions.wantsCommand(context.settings, context.job),
           let problem = try await actions.runCommand(
                context.settings.postCommand.text, job: context.job, file: path, status: "completed") {
            context.warn(problem)
        }
        if PostActions.wantsWebhook(context.settings, context.job),
           let problem = try await actions.post(.make("download.completed", job: context.job, path: finalPath)) {
            context.warn(problem)
        }
    }
}
