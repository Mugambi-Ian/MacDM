import MacDMModels
import Testing

@testable import MacDMQueue

@Test func theQueueKeepsWhyAnArchiveWasNotExtracted() async throws {
    let rig = try await Rig()
    rig.post.state.withLock { $0.manual = true }
    let id = await rig.add()[0]
    await rig.expectActive([id])
    await rig.engine.finish(id)
    await rig.expectStatus(id, .processing)
    var result = try #require(await rig.queue.allJobs().first)
    result.finalPath = "/nowhere/downloads/file1.bin"
    result.extraction = ExtractionResult(problem: "damaged")
    let stream = rig.post.state.withLock { $0.streams[id] }
    stream?.yield(.done(result))
    stream?.finish()
    await rig.expectStatus(id, .completed)
    func problem() async -> String? { await rig.queue.allJobs().first?.extraction?.problem }
    #expect(await problem() == "damaged")
    await rig.queue.setExtraction(id, ExtractionResult(problem: "again"))
    #expect(await problem() == "again")
    await rig.queue.setExtraction(id, nil)
    #expect(await problem() == nil)

    await rig.queue.setExtraction(id, ExtractionResult(problem: "damaged"))
    await rig.queue.restart([id])
    #expect(await problem() == nil)
    // Only a complete download has an archive to speak of.
    await rig.queue.setExtraction(id, ExtractionResult(problem: "x"))
    #expect(await problem() == nil)
}
