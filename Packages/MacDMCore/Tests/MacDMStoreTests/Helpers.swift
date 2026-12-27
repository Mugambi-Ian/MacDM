import Foundation
import MacDMModels
import MacDMTestSupport
import Testing

func makeJob(_ index: Int = 0, status: JobStatus = .paused) -> Job {
    Job(name: "file-\(index).zip",
        sources: [Source(url: URL(string: "http://127.0.0.1/file-\(index).zip")!)],
        destinationDirectory: "/tmp/downloads", status: status, queueIndex: index)
}

/// Writes `jobs.json` directly, as a previous run would have left it.
func writeJobs(_ jobs: [Job], version: Int = 1, to url: URL) throws {
    try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
    try MacDMJSON.encoder().encode(JobsDocument(schemaVersion: version, jobs: jobs)).write(to: url)
}

func readJobs(_ url: URL) throws -> [Job] {
    try MacDMJSON.decoder().decode(JobsDocument.self, from: Data(contentsOf: url)).jobs
}

func write(_ text: String, to url: URL) throws {
    try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
    try Data(text.utf8).write(to: url)
}

func exists(_ url: URL) -> Bool { FileManager.default.fileExists(atPath: url.path(percentEncoded: false)) }

func mode(_ url: URL) throws -> Int {
    let attributes = try FileManager.default.attributesOfItem(atPath: url.path(percentEncoded: false))
    return (attributes[.posixPermissions] as? Int) ?? -1
}

func names(in directory: URL) -> [String] {
    ((try? FileManager.default.contentsOfDirectory(atPath: directory.path(percentEncoded: false))) ?? []).sorted()
}

/// Lets a debounced write, woken by the manual clock, finish.
func eventually(_ condition: () -> Bool) async throws {
    for _ in 0..<12_000 where !condition() { try await Task.sleep(for: .milliseconds(10)) }
    #expect(condition())
}

func sleepers(_ clock: ManualClock, _ count: Int) async throws {
    try await eventually { clock.sleeperCount == count }
}

/// Runs a child to its end. `Process.waitUntilExit` can miss the exit on a concurrency thread and
/// wait for ever, so this takes the termination handler instead. `whileRunning` may kill it.
func runToExit(_ process: Process, whileRunning: () async throws -> Void = {}) async throws {
    let (exits, exit) = AsyncStream.makeStream(of: Void.self)
    process.terminationHandler = { _ in
        exit.yield()
        exit.finish()
    }
    try process.run()
    do {
        try await whileRunning()
    } catch {
        kill(process.processIdentifier, SIGKILL)
        throw error
    }
    for await _ in exits { break }
}
