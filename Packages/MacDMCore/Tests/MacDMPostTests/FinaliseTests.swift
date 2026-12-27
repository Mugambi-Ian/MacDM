import Foundation
import MacDMModels
import Testing
@testable import MacDMPost

struct DuplicateCase: CustomTestStringConvertible, Sendable {
    var testDescription: String
    var policy: DuplicatePolicy
    var choice: DuplicateChoice = .keepBoth
    var origin: JobOrigin = .manual
    /// Name the job ends with; nil when the new download is discarded.
    var saved: String?
    var folder: [String: String]
    var trash: [String: String]

    private static let kept = ["a.bin": "old", "a (1).bin": "new"]

    static let all: [DuplicateCase] = [
        DuplicateCase(testDescription: "number", policy: .number, saved: "a (1).bin", folder: kept, trash: [:]),
        DuplicateCase(testDescription: "overwrite", policy: .overwrite, saved: "a.bin",
                      folder: ["a.bin": "new"], trash: ["a.bin": "old"]),
        DuplicateCase(testDescription: "skip", policy: .skip, saved: nil,
                      folder: ["a.bin": "old"], trash: ["a.bin.macdmpart": "new"]),
        DuplicateCase(testDescription: "ask, replace", policy: .ask, choice: .replace, saved: "a.bin",
                      folder: ["a.bin": "new"], trash: ["a.bin": "old"]),
        DuplicateCase(testDescription: "ask, keep both", policy: .ask, choice: .keepBoth, saved: "a (1).bin",
                      folder: kept, trash: [:]),
        DuplicateCase(testDescription: "ask, skip", policy: .ask, choice: .skip, saved: nil,
                      folder: ["a.bin": "old"], trash: ["a.bin.macdmpart": "new"]),
        DuplicateCase(testDescription: "drag and drop may overwrite", policy: .overwrite, origin: .dragDrop,
                      saved: "a.bin", folder: ["a.bin": "new"], trash: ["a.bin": "old"]),
    ] + [JobOrigin.browser(name: "x"), .clipboard, .urlScheme, .service, .shortcut].map { origin in
        DuplicateCase(testDescription: "captured (\(origin)) never overwrites", policy: .overwrite, origin: origin,
                      saved: "a (1).bin", folder: kept, trash: [:])
    } + [
        DuplicateCase(testDescription: "a feed never overwrites", policy: .overwrite, origin: .feed(id: UUID(), itemGUID: "g"),
                      saved: "a (1).bin", folder: kept, trash: [:]),
        DuplicateCase(testDescription: "a feed's file, ask, replace", policy: .ask, choice: .replace, origin: .feed(id: UUID(), itemGUID: "g"),
                      saved: "a.bin", folder: ["a.bin": "new"], trash: ["a.bin": "old"]),
    ]
}

@Suite struct FinaliseTests {
    @Test(arguments: DuplicateCase.all)
    func P1_duplicatePolicies(_ row: DuplicateCase) async throws {
        var world = try World()
        world.settings.duplicatePolicy = row.policy
        world.prompt = FakePrompt(row.choice)
        try world.write("a.bin")
        let job = world.job("a.bin", origin: row.origin)
        let outcome = await world.run(job, partPath: try world.part(for: job))

        let done = try #require(outcome.job)
        #expect(world.listing() == Set(row.folder.keys))
        for (name, contents) in row.folder { #expect(world.read(name) == contents) }
        #expect(world.trash.contents == row.trash)
        #expect(done.finalPath == row.saved.map { world.downloads.appending(path: $0).path(percentEncoded: false) })
        #expect(done.name == row.saved ?? "a.bin")
        #expect(done.completedAt != nil)
        #expect(done.status == .processing)
        #expect(done.warnings.isEmpty == (row.saved != nil))
        #expect(world.system.finished.map(\.lastPathComponent) == [row.saved].compactMap { $0 })
        #expect(try world.resume.load(job.id) == nil)
        #expect(await world.prompt.asked.count == (row.policy == .ask ? 1 : 0))
    }

    @Test func P1_noConflictKeepsTheName() async throws {
        var world = try World()
        world.settings.duplicatePolicy = .ask
        let job = world.job("Résumé 50% #1?.pdf")
        let outcome = await world.run(job, partPath: try world.part(for: job))

        #expect(outcome.job?.name == job.name)
        #expect(world.listing() == [job.name])
        #expect(await world.prompt.asked.isEmpty)
        #expect(outcome.stages == [.finalising])
    }

    @Test func P1_multiPartSuffixStaysWhole() async throws {
        let world = try World()
        try world.write("x.part01.rar")
        let job = world.job("x.part01.rar")
        let outcome = await world.run(job, partPath: try world.part(for: job))
        #expect(outcome.job?.name == "x (1).part01.rar")
    }

    @Test(arguments: [DuplicatePolicy.overwrite, .skip])
    func P1_folderWithTheSameNameIsNeverTrashed(_ policy: DuplicatePolicy) async throws {
        var world = try World()
        world.settings.duplicatePolicy = policy
        try FileManager.default.createDirectory(at: world.downloads.appending(path: "a"),
                                                withIntermediateDirectories: false)
        let job = world.job("a")
        let outcome = await world.run(job, partPath: try world.part(for: job))

        #expect(outcome.job?.name == "a (1)")
        #expect(world.listing() == ["a", "a (1)"])
        #expect(world.trash.contents.isEmpty)
    }

    @Test func missingPartTouchesNothing() async throws {
        var world = try World()
        world.settings.duplicatePolicy = .overwrite
        try world.write("a.bin")
        let job = world.job("a.bin")
        let outcome = await world.run(job, partPath: world.downloads.appending(path: "gone").path(percentEncoded: false))

        #expect(outcome.error?.code == "partFileMissing")
        #expect(world.read("a.bin") == "old")
        #expect(world.trash.contents.isEmpty)
    }

    @Test func trashFailureKeepsBothFiles() async throws {
        var world = try World(trashFails: true)
        world.settings.duplicatePolicy = .overwrite
        try world.write("a.bin")
        let job = world.job("a.bin")
        let part = try world.part(for: job)
        let outcome = await world.run(job, partPath: part)

        #expect(outcome.error?.code == "trashFailed")
        #expect(world.read("a.bin") == "old")
        #expect(world.read("a.bin.macdmpart") == "new")
        #expect(try world.resume.load(job.id) != nil)
    }

    @Test func nameCannotLeaveTheFolder() async throws {
        let world = try World()
        var job = world.job("a.bin")
        let part = try world.part(for: job)
        job.name = "../escape"
        let outcome = await world.run(job, partPath: part)

        let path = try #require(outcome.job?.finalPath)
        #expect(URL(filePath: path).deletingLastPathComponent().lastPathComponent == "downloads")
    }

    @Test func P2_finalisedFileHasAttributesAndDate() async throws {
        let world = try World()
        let referer = URL(string: "http://me:pw@127.0.0.1:3/page?q=1")!
        let job = world.job("a.dmg", referer: referer)
        let outcome = await world.run(job, partPath: try world.part(for: job))
        let path = try #require(outcome.job?.finalPath)
        let file = URL(filePath: path)

        let source = "http://127.0.0.1:2/real/file?sig=xyz"
        let page = "http://127.0.0.1:3/page?q=1"
        let whereFroms = try #require(attribute(FileMetadata.whereFromsName, of: path))
        #expect(whereFroms.starts(with: Data("bplist00".utf8)))
        #expect(try PropertyListSerialization.propertyList(from: whereFroms, format: nil) as? [String] == [source, page])

        #expect(attribute("com.apple.quarantine", of: path) != nil)
        let properties = try #require(try file.resourceValues(forKeys: [.quarantinePropertiesKey]).quarantineProperties)
        #expect(properties["LSQuarantineAgentName"] as? String == "MacDM")
        #expect(properties["LSQuarantineType"] as? String == "LSQuarantineTypeWebDownload")

        let modified = try FileManager.default.attributesOfItem(atPath: path)[.modificationDate] as? Date
        #expect(modified == World.lastModifiedDate)
        // Temporary folders are not indexed, so `mdls` has nothing to show there. This asks
        // Spotlight's importer what it would index for the file.
        #expect(try spotlightAttributes(path).contains(source))
        #expect(world.system.finished.map { $0.path(percentEncoded: false) } == [path])
        #expect(outcome.job?.warnings == [])
    }

    @Test func P2_withoutServerDetailsTheFileIsStillFinished() async throws {
        let world = try World()
        let job = world.job("a.bin")
        let part = try world.part(for: job)
        world.resume.delete(job.id)
        let outcome = await world.run(job, partPath: part)
        let path = try #require(outcome.job?.finalPath)

        let data = try #require(attribute(FileMetadata.whereFromsName, of: path))
        #expect(try PropertyListSerialization.propertyList(from: data, format: nil) as? [String]
            == [World.address.absoluteString])
        let modified = try #require(FileManager.default.attributesOfItem(atPath: path)[.modificationDate] as? Date)
        #expect(modified.timeIntervalSinceNow > -60)
    }

    @Test(arguments: [
        "Tue, 15 Nov 1994 12:45:26 GMT", "Tuesday, 15-Nov-94 12:45:26 GMT", "Tue Nov 15 12:45:26 1994",
    ])
    func httpDates(_ text: String) {
        #expect(FileMetadata.httpDate(text) == World.lastModifiedDate)
    }

    @Test(arguments: ["", "yesterday", "2024-01-01", String(repeating: "1", count: 65)])
    func badHTTPDates(_ text: String) {
        #expect(FileMetadata.httpDate(text) == nil)
    }
}

func attribute(_ name: String, of path: String) -> Data? {
    let size = getxattr(path, name, nil, 0, 0, 0)
    guard size >= 0 else { return nil }
    var data = Data(count: size)
    let read = data.withUnsafeMutableBytes { getxattr(path, name, $0.baseAddress, size, 0, 0) }
    return read == size ? data : nil
}

private func spotlightAttributes(_ path: String) throws -> String {
    let process = Process()
    let output = Pipe()
    process.executableURL = URL(filePath: "/usr/bin/mdimport")
    process.arguments = ["-t", "-d3", path]
    process.standardOutput = output
    process.standardError = output
    try process.run()
    let data = output.fileHandleForReading.readDataToEndOfFile()
    process.waitByPolling()
    return String(decoding: data, as: UTF8.self)
}
