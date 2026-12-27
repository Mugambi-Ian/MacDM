import Foundation
import MacDMModels
import MacDMTestSupport
import Testing
@testable import MacDMPost

private struct FailingStage: PipelineStage {
    let stage = PostStage.extracting
    func isNeeded(_ context: PostContext) -> Bool { true }
    func run(_ context: inout PostContext) async throws { throw JobError(code: "test", message: "no") }
}

private struct MismatchStage: PipelineStage {
    let stage = PostStage.verifying
    func isNeeded(_ context: PostContext) -> Bool { true }
    func run(_ context: inout PostContext) async throws {
        throw ChecksumMismatch(error: JobError(code: "checksumMismatch", message: "no"), actual: "ab12")
    }
}

private struct SlowStage: PipelineStage {
    let stage = PostStage.actions
    func isNeeded(_ context: PostContext) -> Bool { true }
    func run(_ context: inout PostContext) async throws { try await Task.sleep(for: .seconds(60)) }
}

@Suite struct PipelineTests {
    @Test func laterStagesAreRegisteredAndSkipped() async throws {
        #expect(PostPipeline.stages.map(\.stage)
            == [.verifying, .sorting, .finalising, .extracting, .actions, .afterAll])
        var world = try World()
        world.settings.sortIntoCategoryFolders = true
        world.settings.autoExtract = true
        // Without a hash to check, a set to extract, or actions configured, only M1's stages run.
        let job = world.job("a.zip")
        let outcome = await world.run(job, partPath: try world.part(for: job))
        #expect(outcome.stages == [.sorting, .finalising])
        #expect(outcome.job?.verification == VerificationState.none)
    }

    @Test func aFailedStageStopsThePipeline() async throws {
        let world = try World()
        let job = world.job("a.bin")
        let part = try world.part(for: job)
        let processor = world.processor(stages: [FailingStage(), FinaliseStage()])
        let outcome = await Outcome(processor.run(job, partPath: part))

        #expect(outcome.stages == [.extracting])
        #expect(outcome.error?.code == "test")
        #expect(world.read("a.bin.macdmpart") == "new")
    }

    @Test func P4_aMismatchReportsTheActualHash() async throws {
        let world = try World()
        let job = world.job("a.bin")
        let part = try world.part(for: job)
        let outcome = await Outcome(world.processor(stages: [MismatchStage(), FinaliseStage()]).run(job, partPath: part))
        #expect(outcome.error?.code == "checksumMismatch")
        #expect(outcome.actualSHA256 == "ab12")
        #expect(world.read("a.bin.macdmpart") == "new")
    }

    /// Without a test's own Trash, the app's is used.
    @Test func theTrashIsTheAppsOwn() async throws {
        var world = try World()
        world.settings.duplicatePolicy = .overwrite
        try world.write("a.bin")
        let settings = world.settings
        let processor = PostProcessor(environment: PostEnvironment(
            paths: world.temporary.paths, settings: { settings }, resumeStore: world.resume, secrets: MemorySecretStore(),
            allJobs: { [] }, system: world.system, prompt: world.prompt, tools: NoTools(), clock: ManualClock()))
        let job = world.job("a.bin")
        let outcome = await Outcome(processor.run(job, partPath: try world.part(for: job)))
        // The fake system refuses, so nothing is replaced.
        #expect(outcome.error?.code == "trashFailed")
        #expect(world.read("a.bin") == "old")
    }

    @Test func cancelWhileAskingTouchesNothing() async throws {
        var world = try World()
        world.settings.duplicatePolicy = .ask
        world.prompt = FakePrompt(.replace, holds: true)
        try world.write("a.bin")
        let job = world.job("a.bin")
        let part = try world.part(for: job)
        let processor = world.processor()
        let stream = processor.run(job, partPath: part)
        while await world.prompt.asked.isEmpty { await Task.yield() }
        await processor.cancel(job.id)
        await world.prompt.release()
        let outcome = await Outcome(stream)

        #expect(outcome.error?.code == "cancelled")
        #expect(world.read("a.bin") == "old")
        #expect(world.read("a.bin.macdmpart") == "new")
        #expect(world.trash.contents.isEmpty)
        #expect(try world.resume.load(job.id) != nil)
    }

    @Test func cancelAfterTheFileIsSavedStillReportsIt() async throws {
        let world = try World()
        let job = world.job("a.bin")
        let part = try world.part(for: job)
        let processor = world.processor(stages: [FinaliseStage(), SlowStage()])
        var events: [PostEvent] = []
        for await event in processor.run(job, partPath: part) {
            events.append(event)
            if event == .stage(.actions) { await processor.cancel(job.id) }
        }

        guard case .done(let done) = events.last else {
            Issue.record("expected done")
            return
        }
        #expect(done.finalPath != nil)
        #expect(done.warnings.count == 1)
    }

    @Test func cancellingAnUnknownJobDoesNothing() async throws {
        let world = try World()
        await world.processor().cancel(UUID())
    }
}
