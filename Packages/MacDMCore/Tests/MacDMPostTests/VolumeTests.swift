import Foundation
import MacDMModels
import MacDMTestSupport
import Testing
@testable import MacDMPost

/// A small disk image: a second volume, without privileges.
private final class SmallVolume {
    let url: URL
    private let temporary: TemporaryDirectory

    init(megabytes: Int) async throws {
        temporary = try TemporaryDirectory()
        url = temporary.url.appending(path: "volume", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        let image = temporary.url.appending(path: "volume.dmg").path(percentEncoded: false)
        try await Self.hdiutil("create", "-size", "\(megabytes)m", "-fs", "HFS+", "-volname", "MACDMTEST", "-quiet", image)
        try await Self.hdiutil("attach", image, "-nobrowse", "-noverify", "-quiet", "-mountpoint", url.path(percentEncoded: false))
    }

    deinit { try? Self.start(["detach", url.path(percentEncoded: false), "-force", "-quiet"]).waitByPolling() }

    private static func start(_ arguments: [String]) throws -> Process {
        let process = Process()
        process.executableURL = URL(filePath: "/usr/bin/hdiutil")
        process.arguments = arguments
        try process.run()
        return process
    }

    private static func hdiutil(_ arguments: String...) async throws {
        let process = try start(arguments)
        guard try await process.exited(), process.terminationStatus == 0 else {
            throw CocoaError(.featureUnsupported)
        }
    }
}

/// The folder of a job was changed to another disk after its part file was made.
@Suite struct VolumeTests {
    private func names(_ folder: URL) -> Set<String> {
        let names = (try? FileManager.default.contentsOfDirectory(atPath: folder.path(percentEncoded: false))) ?? []
        return Set(names.filter { ![".Trashes", ".fseventsd", ".HFS+ Private Directory Data\r"].contains($0) })
    }

    @Test(arguments: [DuplicatePolicy.number, .overwrite, .skip])
    func aPartOnAnotherVolumeIsCopied(_ policy: DuplicatePolicy) async throws {
        let volume = try await SmallVolume(megabytes: 12)
        defer { withExtendedLifetime(volume) {} }
        var world = try World()
        world.settings.duplicatePolicy = policy
        try world.write("a.bin", "old", in: volume.url)
        var job = world.job("a.bin")
        let contents = String(repeating: "0123456789abcdef", count: 300_000)
        let part = try world.part(for: job, contents: contents)
        job.destinationDirectory = volume.url.path(percentEncoded: false)
        let outcome = await world.run(job, partPath: part)

        let done = try #require(outcome.job)
        #expect(world.listing().isEmpty)
        #expect(try world.resume.load(job.id) == nil)
        switch policy {
        case .skip:
            #expect(done.finalPath == nil)
            #expect(names(volume.url) == ["a.bin"])
            #expect(world.trash.contents["a.bin.macdmpart"] == contents)
        default:
            let name = policy == .number ? "a (1).bin" : "a.bin"
            let file = volume.url.appending(path: name)
            #expect(done.finalPath == file.path(percentEncoded: false))
            #expect(try String(contentsOf: file, encoding: .utf8) == contents)
            #expect(names(volume.url) == Set(["a.bin", name]))
            #expect(world.trash.contents == (policy == .number ? [:] : ["a.bin": "old"]))
            #expect(attribute(FileMetadata.whereFromsName, of: file.path(percentEncoded: false)) != nil)
            #expect(outcome.events.contains(.fraction(1)))
        }
    }

    @Test func aFullTargetVolumeLeavesEverythingAsItWas() async throws {
        let volume = try await SmallVolume(megabytes: 4)
        defer { withExtendedLifetime(volume) {} }
        var world = try World()
        world.settings.duplicatePolicy = .overwrite
        try world.write("a.bin", "old", in: volume.url)
        var job = world.job("a.bin")
        let part = try world.part(for: job, contents: String(repeating: "0123456789abcdef", count: 500_000))
        job.destinationDirectory = volume.url.path(percentEncoded: false)
        let outcome = await world.run(job, partPath: part)

        #expect(outcome.error?.code == "insufficientDiskSpace")
        #expect(names(volume.url) == ["a.bin"])
        #expect(world.trash.contents.isEmpty)
        #expect(world.listing() == ["a.bin.macdmpart"])
        #expect(try world.resume.load(job.id) != nil)
    }

    @Test func aDestinationThatWentMissingIsMadeAgain() async throws {
        let world = try World()
        var job = world.job("a.bin")
        let part = try world.part(for: job)
        job.destinationDirectory = world.temporary.url.appending(path: "gone/deeper").path(percentEncoded: false)
        let outcome = await world.run(job, partPath: part)
        #expect(outcome.job?.finalPath == job.destinationDirectory + "/a.bin")
    }
}
