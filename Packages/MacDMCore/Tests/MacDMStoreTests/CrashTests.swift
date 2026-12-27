import Foundation
import MacDMModels
import MacDMTestSupport
import Testing

@testable import MacDMStore

/// S3. The child is this test runner started again with a filter naming the writer below, so it is a
/// separate process using the real store, and no extra executable is needed.
@Suite struct CrashTests {
    private static let childVariable = "MACDM_S3_CHILD_DIR"

    @Test(.enabled(if: ProcessInfo.processInfo.environment[childVariable] != nil))
    func s3ChildWriter() async throws {
        let directory = URL(filePath: ProcessInfo.processInfo.environment[Self.childVariable]!,
                            directoryHint: .isDirectory)
        let store = FileJobStore(paths: AppPaths(dataDirectory: directory, hyperDMDirectory: directory,
                                                 defaultDownloadDirectory: directory))
        _ = try await store.loadAll()
        let parent = getppid()
        for index in 0..<1_000 where getppid() == parent {
            await store.upsert(makeJob(index))
            // Write every time, so the kill is likely to land inside a write.
            try await store.flush()
        }
    }

    /// The runner's own arguments without its filters. Filters add to each other, so keeping them would
    /// make the child run this suite again.
    private static func childArguments() -> [String] {
        var arguments: [String] = []
        var remaining = CommandLine.arguments.dropFirst()
        while let argument = remaining.popFirst() {
            if argument == "--filter" || argument == "--skip" {
                _ = remaining.popFirst()
            } else if !argument.hasPrefix("--filter=") && !argument.hasPrefix("--skip=") {
                arguments.append(argument)
            }
        }
        return arguments + ["--filter", "s3ChildWriter"]
    }

    // Never in a child: a child that reached this would start children of its own.
    @Test(.enabled(if: ProcessInfo.processInfo.environment[childVariable] == nil), .timeLimit(.minutes(2)))
    func s3_killDuringUpsertsNeverTruncatesJobsFile() async throws {
        let temp = try TemporaryDirectory()
        var interrupted = 0
        for round in 0..<8 {
            let paths = temp.paths
            let directory = paths.dataDirectory.appending(path: "round-\(round)", directoryHint: .isDirectory)
            let jobsFile = directory.appending(path: "jobs.json")

            let child = Process()
            child.executableURL = URL(filePath: CommandLine.arguments[0])
            child.arguments = Self.childArguments()
            var environment = ProcessInfo.processInfo.environment
            environment[Self.childVariable] = directory.path(percentEncoded: false)
            child.environment = environment
            child.standardOutput = FileHandle.nullDevice
            child.standardError = FileHandle.nullDevice
            try await runToExit(child) {
                while !exists(jobsFile), child.isRunning { try await Task.sleep(for: .milliseconds(2)) }
                try await Task.sleep(for: .milliseconds(Int.random(in: 0...400)))
                if child.isRunning { kill(child.processIdentifier, SIGKILL) }
            }

            try #require(exists(jobsFile), "the child wrote nothing")
            let jobs = try readJobs(jobsFile)
            #expect(jobs.map(\.queueIndex) == Array(0..<jobs.count))
            if child.terminationReason == .uncaughtSignal, jobs.count < 1_000 { interrupted += 1 }

            let survivor = FileJobStore(paths: AppPaths(dataDirectory: directory, hyperDMDirectory: directory,
                                                        defaultDownloadDirectory: directory))
            #expect(try await survivor.loadAll().count == jobs.count)
            #expect(await survivor.notice() == nil)
            #expect(!names(in: directory).contains { $0.contains(".tmp-") })
        }
        #expect(interrupted > 0, "no child was killed while writing")
    }
}
