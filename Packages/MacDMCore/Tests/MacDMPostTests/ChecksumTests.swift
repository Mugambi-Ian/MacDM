import CryptoKit
import Foundation
import MacDMModels
import MacDMTestSupport
import Synchronization
import Testing
@testable import MacDMPost

private func hex(_ text: String) -> String {
    SHA256.hash(data: Data(text.utf8)).map { String(format: "%02x", $0) }.joined()
}

@Suite struct ChecksumTests {
    @Test func P4_aMatchPasses() async throws {
        let world = try World()
        var job = world.job("a.bin")
        job.expectedSHA256 = hex("new")
        let outcome = await world.run(job, partPath: try world.part(for: job))
        #expect(outcome.stages == [.verifying, .finalising])
        #expect(outcome.job?.verification == .passed)
        #expect(world.read("a.bin") == "new")
    }

    @Test func P4_aMismatchFailsAndKeepsThePartFile() async throws {
        let world = try World()
        var job = world.job("a.bin")
        job.expectedSHA256 = hex("something else")
        let outcome = await world.run(job, partPath: try world.part(for: job))
        #expect(outcome.stages == [.verifying])
        #expect(outcome.error?.code == "checksumMismatch")
        #expect(outcome.error?.message == "The file does not match the SHA-256 you provided.")
        #expect(outcome.actualSHA256 == hex("new"))
        #expect(world.read("a.bin.macdmpart") == "new")
        #expect(world.read("a.bin") == nil)
        #expect(try world.resume.load(job.id) != nil)
    }

    @Test func aStoredValueThatIsNotAHashDoesNotPass() async throws {
        let world = try World()
        var job = world.job("a.bin")
        job.expectedSHA256 = "not a hash"
        let outcome = await world.run(job, partPath: try world.part(for: job))
        #expect(outcome.error?.code == "checksumMismatch")
    }

    @Test func nothingIsCheckedWhenVerificationIsOff() async throws {
        var world = try World()
        world.settings.verifyChecksums = false
        #expect(!Checksum.isActive(world.settings))
        #expect(Checksum.isActive(Settings()))
        var job = world.job("a.bin")
        job.expectedSHA256 = hex("something else")
        let outcome = await world.run(job, partPath: try world.part(for: job))
        #expect(outcome.stages == [.finalising])
        #expect(outcome.job?.verification == VerificationState.none)
    }

    @Test func normalisesWhatTheOwnerPastes() {
        let hash = hex("x")
        #expect(Checksum.normalise("  \(hash.uppercased())\n") == hash)
        #expect(Checksum.normalise("\(hash)  file.zip") == hash)
        for bad in ["", "abc", String(hash.dropLast()), hash + "0", String(repeating: "g", count: 64),
                    String(repeating: "١", count: 64)] {
            #expect(Checksum.normalise(bad) == nil, "\(bad)")
        }
    }

    @Test func hashesALargeFileInStepsAndReportsProgress() async throws {
        let temporary = try TemporaryDirectory()
        let file = temporary.url.appending(path: "big")
        let data = Data((0..<(3 * Checksum.chunkSize + 17)).map { UInt8(truncatingIfNeeded: $0 &* 31) })
        try data.write(to: file)
        let seen = Mutex<[Double]>([])
        let hash = try await Checksum.sha256(of: file) { value in seen.withLock { $0.append(value) } }
        #expect(hash == SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined())
        let values = seen.withLock { $0 }
        #expect(values.count >= 4)
        #expect(values == values.sorted() && values.last == 1)
    }

    @Test func cancellingStopsTheHash() async throws {
        let temporary = try TemporaryDirectory()
        let file = temporary.url.appending(path: "big")
        try Data(count: 4 * Checksum.chunkSize).write(to: file)
        let task = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return try await Checksum.sha256(of: file)
        }
        await #expect(throws: CancellationError.self) { _ = try await task.value }
    }

    @Test func aPipeOrFolderIsNotRead() async throws {
        let temporary = try TemporaryDirectory()
        let pipe = temporary.url.appending(path: "pipe")
        #expect(mkfifo(pipe.path(percentEncoded: false), 0o600) == 0)
        for file in [pipe, temporary.url] {
            await #expect(throws: JobError.self) { _ = try await Checksum.sha256(of: file) }
        }
    }
}
