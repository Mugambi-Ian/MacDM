import Foundation
@testable import MacDMImport
import MacDMModels
import MacDMTestSupport
import Testing

private let mebibyte = HyperDMFixture.mebibyte

/// 32 MiB in 8 segments with 2 MiB of progress each: 16 MiB recorded, about 8 MiB kept.
private func download(url: String = "https://files.example.com/a.bin?key=1", name: String = "a.bin") -> HyperDMFixture.Download {
    HyperDMFixture.Download(name: name, url: url, size: 32 * mebibyte,
                            segments: HyperDMFixture.segments(total: 32 * mebibyte, count: 8, progress: 2 * mebibyte))
}

/// The smallest client that can continue a resume state: one conditional request per segment. It
/// proves the adoption output against the range server without the real engine.
private func continueDownload(_ state: ResumeState) async throws -> (statuses: Set<Int>, fetched: Int64) {
    let configuration = URLSessionConfiguration.ephemeral
    configuration.urlCache = nil
    LoopbackGuard.install(in: configuration)
    let session = URLSession(configuration: configuration)
    defer { session.invalidateAndCancel() }
    let handle = try FileHandle(forWritingTo: URL(filePath: state.partPath))
    defer { try? handle.close() }
    var statuses = Set<Int>()
    var fetched: Int64 = 0
    for segment in state.segments where !segment.isComplete {
        var request = URLRequest(url: state.sources[0].originalURL)
        request.setValue("bytes=\(segment.cursor)-\(segment.end - 1)", forHTTPHeaderField: "Range")
        request.setValue(state.etag ?? state.lastModified, forHTTPHeaderField: "If-Range")
        let (data, response) = try await session.data(for: request)
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        statuses.insert(status)
        guard status == 206 else { break }
        try handle.seek(toOffset: UInt64(segment.cursor))
        try handle.write(contentsOf: data)
        fetched += Int64(data.count)
    }
    return (statuses, fetched)
}

@Test func I8_adoptionOutputCompletes() async throws {
    let server = try await RangeServer.start()
    defer { server.stop() }
    let fixture = try HyperDMFixture()
    var item = download(url: server.url("a.bin", size: 32 * mebibyte, seed: 5, ["etag": "v1"]).absoluteString)
    item.seed = 5
    item.etag = "\"v1\""
    item.segments?.shuffle()
    try fixture.write([item])
    let before = try fixture.fingerprints()

    let harness = ImportHarness(fixture)
    let report = try await harness.run()
    let state = try await harness.checkAdopted(item)
    #expect(state.partPath == fixture.destinationPath + "/a.bin.macdmpart")
    #expect(state.etag == "\"v1\"" && state.lastModified == HyperDMFixture.lastModified)
    let entry = try #require(report.entry(item.id))
    #expect(entry.result == .adopted)
    #expect(entry.adoptedBytes == state.receivedBytes)
    let rewound = try #require(entry.rewoundBytes)
    #expect(state.receivedBytes + rewound == 16 * mebibyte)
    // At least the fixed 1 MiB per segment, and little more because the content is not zeros.
    #expect(rewound >= 8 * mebibyte && rewound <= 8 * mebibyte + 8 * 8192)
    guard case .hyperDM(let metaPath, let bytes, _) = state.adoptedFrom else { Issue.record("no origin"); return }
    #expect(metaPath == fixture.base(item) + ".meta" && bytes == state.receivedBytes)

    let result = try await continueDownload(state)
    #expect(result.statuses == [206])
    #expect(result.fetched == item.size - 16 * mebibyte + rewound)
    #expect(try HyperDMFixture.sha256(state.partPath) == RangeContent(seed: 5, size: item.size).sha256)
    // Writing to the clone must not reach the original.
    #expect(try fixture.fingerprints() == before)
}

/// The lock of Finder comes along with a clone, which then cannot be written to or even deleted.
@Test func aLockedPartialFileOfHyperDMIsContinuedToo() async throws {
    let fixture = try HyperDMFixture()
    let item = download()
    try fixture.write([item])
    let part = fixture.base(item) + ".part"
    #expect(chflags(part, UInt32(UF_IMMUTABLE)) == 0)
    defer {
        for name in (try? FileManager.default.contentsOfDirectory(atPath: fixture.destinationPath)) ?? [] { chflags(fixture.destinationPath + "/" + name, 0) }
        chflags(part, 0)
    }
    let harness = ImportHarness(fixture)
    let report = try await harness.run()
    #expect(report.entry(item.id)?.result == .adopted)
    let state = try await harness.checkAdopted(item)
    var info = stat()
    #expect(lstat(state.partPath, &info) == 0 && info.st_flags & UInt32(UF_IMMUTABLE) == 0)
    // The original is still locked.
    #expect(lstat(part, &info) == 0 && info.st_flags & UInt32(UF_IMMUTABLE) != 0)
}

@Test func I9_adoptionRewindsOverMissingData() async throws {
    let server = try await RangeServer.start()
    defer { server.stop() }
    let fixture = try HyperDMFixture()
    var item = HyperDMFixture.Download(name: "b.bin", url: server.url("b.bin", size: 40 * mebibyte, seed: 9, ["etag": "v1"]).absoluteString,
                                       size: 40 * mebibyte, seed: 9,
                                       segments: HyperDMFixture.segments(total: 40 * mebibyte, count: 2, progress: 12 * mebibyte))
    item.etag = "\"v1\""
    // The cursors claim 8 MiB, and part of a block, more than was written.
    item.dataEnd = { $0.cursor - 8 * mebibyte - 30_000 }
    try fixture.write([item])
    let before = try fixture.fingerprints()

    let harness = ImportHarness(fixture)
    try await harness.run()
    let state = try await harness.checkAdopted(item)
    for segment in state.segments { #expect(segment.received <= 4 * mebibyte - 30_000 && segment.received > 3 * mebibyte) }
    #expect(try await continueDownload(state).statuses == [206])
    #expect(try HyperDMFixture.sha256(state.partPath) == RangeContent(seed: 9, size: item.size).sha256)
    #expect(try fixture.fingerprints() == before)
}

@Test func I10_changedETagIsRefusedByTheServer() async throws {
    let server = try await RangeServer.start()
    defer { server.stop() }
    let fixture = try HyperDMFixture()
    var item = download(url: server.url("a.bin", size: 32 * mebibyte, ["etag": "new"]).absoluteString)
    item.etag = "\"old\""
    try fixture.write([item])
    let before = try fixture.fingerprints()
    let harness = ImportHarness(fixture)
    try await harness.run()
    // The condition carries HyperDM's tag, so the server answers with the whole file, not a range.
    #expect(try await continueDownload(try await harness.checkAdopted(item)).statuses == [200])
    #expect(try fixture.fingerprints() == before)
}

@Test func I11_hyperDMRunning() async throws {
    let fixture = try HyperDMFixture()
    let first = download()
    let second = HyperDMFixture.Download(name: "none.bin", url: "https://files.example.com/none.bin", size: 5)
    try fixture.write([first, second])
    let before = try fixture.fingerprints()
    let harness = ImportHarness(fixture)
    harness.isRunning.value = true
    let plan = try await harness.importer.makePlan()
    #expect(plan.hyperDMWasRunning)
    #expect(plan.action(first.id) == .importFresh(reason: "Quit Hyper Download Manager to carry over partial downloads"))
    #expect(plan.action(second.id) == .importFresh(reason: "No partial file"))
    let report = try await harness.commit(plan).report
    #expect(report.hyperdmWasRunning)
    #expect(report.jobs.map(\.result) == [.imported, .imported])
    #expect(await harness.inserter.jobs.allSatisfy { $0.status == .paused && $0.receivedBytes == 0 && $0.origin == .hyperDM(adopted: false) })
    #expect(try harness.ownFiles == [])
    #expect(try fixture.fingerprints() == before)
}

/// HyperDM is started between the preview and the import, or while the clone is being made.
@Test(arguments: [false, true]) func I11_hyperDMStartedLater(duringClone: Bool) async throws {
    let fixture = try HyperDMFixture()
    let item = download()
    try fixture.write([item])
    let running = Flag(false), cloned = Flag(false)
    let harness = ImportHarness(fixture, isRunning: running) { hooks in
        let clone = hooks.clone
        hooks.clone = { source, target in
            cloned.value = true
            running.value = true
            return clone(source, target)
        }
    }
    let plan = try await harness.importer.makePlan()
    guard case .adopt = plan.action(item.id) else { Issue.record("not adoptable"); return }
    running.value = !duringClone
    try await harness.commit(plan)
    #expect(cloned.value == duringClone)
    #expect(await harness.inserter.jobs.map(\.origin) == [.hyperDM(adopted: false)])
    #expect(try harness.resume.load(item.id) == nil)
    #expect(try harness.ownFiles == [])
}

@Test(arguments: [
    (nil, nil), ("W/\"weak\"", nil), ("unquoted", nil), ("\"a\r\nX: y\"", "yesterday"),
] as [(String?, String?)])
func I12_noValidator(_ etag: String?, _ lastModified: String?) async throws {
    let fixture = try HyperDMFixture()
    var item = download()
    (item.etag, item.lastModified) = (etag, lastModified)
    try fixture.write([item])
    let harness = ImportHarness(fixture)
    let report = try await harness.run()
    #expect(report.entry(item.id)?.result == .imported)
    #expect(report.entry(item.id)?.reason == "The server gave HyperDM no way to confirm the file is unchanged")
    #expect(await harness.inserter.jobs.count == 1)
    #expect(try harness.resume.load(item.id) == nil)
    #expect(try harness.ownFiles == [])
}

@Test func I12_lastModifiedAloneIsEnough() async throws {
    let fixture = try HyperDMFixture()
    var item = download()
    item.etag = nil
    try fixture.write([item])
    let harness = ImportHarness(fixture)
    try await harness.run()
    #expect(try await harness.checkAdopted(item).etag == nil)
}

// MARK: I13

/// A small exFAT disk image, which cannot clone files. Needs no privileges.
private final class ExFATVolume {
    let temporary: TemporaryDirectory
    let mountPoint: URL

    init() async throws {
        temporary = try TemporaryDirectory()
        mountPoint = temporary.url.appending(path: "volume", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: mountPoint, withIntermediateDirectories: true)
        let image = HyperDMFixture.path(temporary.url.appending(path: "volume.dmg"))
        try await Self.hdiutil("create", "-size", "48m", "-fs", "ExFAT", "-volname", "MACDMTEST", "-quiet", image)
        try await Self.hdiutil("attach", image, "-nobrowse", "-noverify", "-quiet", "-mountpoint", HyperDMFixture.path(mountPoint))
    }

    deinit { try? Self.start(["detach", HyperDMFixture.path(mountPoint), "-force", "-quiet"]).waitByPolling() }

    private static func start(_ arguments: [String]) throws -> Process {
        let process = Process()
        process.executableURL = URL(filePath: "/usr/bin/hdiutil")
        process.arguments = arguments
        try process.run()
        return process
    }

    private static func hdiutil(_ arguments: String...) async throws {
        let process = try start(arguments)
        guard try await process.exited(), process.terminationStatus == 0 else { throw TestFailure(description: "hdiutil \(arguments[0]) failed") }
    }
}

@Test(arguments: [true, false]) func I13_volumeThatCannotClone(agreed: Bool) async throws {
    let volume = try await ExFATVolume()
    defer { withExtendedLifetime(volume) {} }
    let fixture = try HyperDMFixture(destination: volume.mountPoint.appending(path: "downloads", directoryHint: .isDirectory))
    let item = HyperDMFixture.Download(name: "c.bin", url: "https://files.example.com/c.bin", size: 8 * mebibyte,
                                       segments: HyperDMFixture.segments(total: 8 * mebibyte, count: 2, progress: 3 * mebibyte))
    try fixture.write([item])
    let before = try fixture.fingerprints()
    let harness = ImportHarness(fixture)
    let plan = try await harness.importer.makePlan()
    guard case .adopt(let candidate) = plan.action(item.id) else { Issue.record("not adoptable"); return }
    #expect(candidate.needsFullCopy)

    let (report, events) = try await harness.commit(plan, ImportOptions(allowFullCopy: agreed ? [item.id] : []))
    if agreed {
        #expect(report.entry(item.id)?.result == .adopted)
        #expect(events.contains(.copying(item.id, fraction: 1)))
        _ = try await harness.checkAdopted(item)
    } else {
        #expect(report.entry(item.id)?.result == .imported)
        #expect(report.entry(item.id)?.reason == AdoptionRefusal.needsCopy.reason)
        #expect(try harness.ownFiles == [])
    }
    #expect(await harness.inserter.jobs.count == 1)
    #expect(try fixture.fingerprints() == before)
}

/// The volume says it can clone, but the call fails.
@Test(arguments: [ENOTSUP, EXDEV]) func I13_cloneRefused(code: Int32) async throws {
    let fixture = try HyperDMFixture()
    let item = download()
    try fixture.write([item])
    let before = try fixture.fingerprints()
    let declined = ImportHarness(fixture) { $0.clone = { _, _ in code } }
    #expect(try await declined.run().entry(item.id)?.reason == AdoptionRefusal.needsCopy.reason)
    #expect(try declined.ownFiles == [])

    let full = ImportHarness(fixture) { hooks in
        hooks.clone = { _, _ in code }
        hooks.freeBytes = { _ in 1000 }
    }
    let options = ImportOptions(allowFullCopy: [item.id])
    #expect(try await full.run(options).entry(item.id)?.reason == AdoptionRefusal.noSpace.reason)
    #expect(try full.ownFiles == [])

    let agreed = ImportHarness(fixture) { $0.clone = { _, _ in code } }
    #expect(try await agreed.run(options).entry(item.id)?.result == .adopted)
    _ = try await agreed.checkAdopted(item)
    #expect(try fixture.fingerprints() == before)
}

// MARK: I14 and the eligibility checks

@Test func I14_nothingOfHyperDMsIsTouched() async throws {
    let fixture = try HyperDMFixture()
    let good = download()
    var damaged = download(url: "https://files.example.com/damaged", name: "damaged.bin")
    damaged.metaTotal = 5
    var running = download(url: "https://files.example.com/failed", name: "failed.bin")
    running.fields["status"] = .object(["kind": .string("failed")])
    try fixture.write([good, damaged, running])
    // HyperDM's files stay usable even when they are read-only.
    try FileManager.default.setAttributes([.posixPermissions: 0o444], ofItemAtPath: fixture.base(good) + ".part")
    let before = try fixture.fingerprints()
    #expect(before.count == 7)
    let harness = ImportHarness(fixture)
    let report = try await harness.run()
    #expect(report.jobs.map(\.result) == [.adopted, .imported, .adopted])
    _ = try await harness.checkAdopted(good)
    #expect(await harness.inserter.jobs.last?.status == .failed)
    #expect(try fixture.fingerprints() == before)
    try await harness.run()
    #expect(try fixture.fingerprints() == before)
}

struct Refused: Sendable, CustomTestStringConvertible {
    var testDescription: String
    var expected: AdoptionRefusal
    var change: @Sendable (inout HyperDMFixture.Download) -> Void = { _ in }
    /// After the files have been written.
    var damage: @Sendable (_ base: String) throws -> Void = { _ in }
}

@Test(arguments: [
    Refused(testDescription: "A2 meta damaged", expected: .unrecognised, damage: {
        try Data([1, 2, 3]).write(to: URL(filePath: $0 + ".meta"))
        try HyperDMFixture.age(URL(filePath: $0 + ".meta"))
    }),
    Refused(testDescription: "A3 other address", expected: .otherAddress, change: { $0.metaURL = "https://files.example.com/other" }),
    Refused(testDescription: "A4 meta total differs from job", expected: .sizeMismatch, change: { $0.fields["size"] = .int(31 * 1_048_576) }),
    Refused(testDescription: "A4 job without a size", expected: .sizeMismatch, change: { $0.fields["size"] = .null }),
    Refused(testDescription: "A4 part file too short", expected: .sizeMismatch, damage: {
        #expect(truncate($0 + ".part", 1000) == 0)
        try HyperDMFixture.age(URL(filePath: $0 + ".part"))
    }),
    Refused(testDescription: "A6 part just written", expected: .stillChanging, damage: {
        try HyperDMFixture.age(URL(filePath: $0 + ".part"), seconds: 1)
    }),
    Refused(testDescription: "A6 meta dated in the future", expected: .stillChanging, damage: {
        try HyperDMFixture.age(URL(filePath: $0 + ".meta"), seconds: -600)
    }),
    Refused(testDescription: "A7 under 1 MiB", expected: .tooLittle, change: {
        $0.segments = HyperDMFixture.segments(total: $0.size, count: 8, progress: 131_071)
    }),
    Refused(testDescription: "nothing left after the rewind", expected: .tooLittle, change: {
        $0.segments = HyperDMFixture.segments(total: $0.size, count: 8, progress: 1_048_576)
    }),
    Refused(testDescription: "no data at all behind the cursors", expected: .tooLittle, change: { $0.dataEnd = { $0.start } }),
    Refused(testDescription: "part missing", expected: .noPartialFile, damage: { try FileManager.default.removeItem(atPath: $0 + ".part") }),
    Refused(testDescription: "part is a symbolic link", expected: .noPartialFile, damage: {
        try FileManager.default.moveItem(atPath: $0 + ".part", toPath: $0 + ".real")
        try FileManager.default.createSymbolicLink(atPath: $0 + ".part", withDestinationPath: $0 + ".real")
        try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSinceNow: -3600)], ofItemAtPath: $0 + ".real")
    }),
])
func adoptionRefused(_ refused: Refused) async throws {
    let fixture = try HyperDMFixture()
    var item = download()
    refused.change(&item)
    try fixture.write([item])
    try refused.damage(fixture.base(item))
    let harness = ImportHarness(fixture)
    let report = try await harness.run()
    #expect(report.entry(item.id)?.result == .imported)
    #expect(report.entry(item.id)?.reason == refused.expected.reason)
    let job = try #require(await harness.inserter.jobs.first)
    #expect(job.receivedBytes == 0 && job.origin == .hyperDM(adopted: false) && job.status == .paused)
    #expect(try harness.resume.load(item.id) == nil)
    #expect(try harness.ownFiles.filter { $0.hasSuffix(".macdmpart") } == [])
}

/// The files change after the preview was made.
@Test func adoptionChecksAgainAtCommit() async throws {
    let fixture = try HyperDMFixture()
    let item = download()
    try fixture.write([item])
    let harness = ImportHarness(fixture)
    let plan = try await harness.importer.makePlan()
    // A date in the future counts as recent however long a busy Mac takes to get there.
    try HyperDMFixture.age(URL(filePath: fixture.base(item) + ".part"), seconds: -3_600)
    #expect(try await harness.commit(plan).report.entry(item.id)?.reason == AdoptionRefusal.stillChanging.reason)
    #expect(try harness.ownFiles == [])
}

@Test func adoptionDiscardedWhenMetaChangesDuringClone() async throws {
    let fixture = try HyperDMFixture()
    let item = download()
    try fixture.write([item])
    let meta = URL(filePath: fixture.base(item) + ".meta")
    let harness = ImportHarness(fixture) { hooks in
        let clone = hooks.clone
        hooks.clone = { source, target in
            try? HyperDMFixture.age(meta, seconds: 100)
            return clone(source, target)
        }
    }
    #expect(try await harness.run().entry(item.id)?.reason == AdoptionRefusal.stillChanging.reason)
    #expect(try harness.ownFiles == [])
}

private struct FailingResumeStore: ResumeStoring {
    func load(_ id: Job.ID) throws -> ResumeState? { nil }
    func save(_ state: ResumeState) throws { throw CocoaError(.fileWriteOutOfSpace) }
    func delete(_ id: Job.ID) {}
}

@Test func adoptionUndoneWhenSidecarCannotBeSaved() async throws {
    let fixture = try HyperDMFixture()
    let item = download()
    try fixture.write([item])
    let inserter = RecordingInserter()
    var hooks = ImportHooks()
    hooks.writeFile = { _, _, _ in }
    let importer = HyperDMImporter(
        environment: ImportEnvironment(paths: fixture.paths, existingJobs: { [] }, inserter: inserter, resumeStore: FailingResumeStore(),
                                       secrets: MemorySecretStore(), settings: MemorySettingsStore(), isHyperDMRunning: { false }),
        hooks: hooks)
    for await _ in await importer.commit(try await importer.makePlan(), options: ImportOptions()) {}
    #expect(await inserter.jobs.map(\.origin) == [.hyperDM(adopted: false)])
    #expect(try FileManager.default.contentsOfDirectory(atPath: fixture.destinationPath).filter { $0.hasSuffix(".macdmpart") } == [])
}

@Test func adoptionTurnedOff() async throws {
    let fixture = try HyperDMFixture()
    let item = download()
    try fixture.write([item])
    let harness = ImportHarness(fixture)
    #expect(try await harness.run(ImportOptions(adoptPartialFiles: false)).entry(item.id)?.result == .imported)
    #expect(try harness.ownFiles == [])
}

// MARK: Finding the files

@Test func candidateFoundByScan() async throws {
    let fixture = try HyperDMFixture()
    var item = download()
    item.infix = "other-naming"
    try fixture.write([item])
    try Data("junk".utf8).write(to: fixture.destination.appending(path: "zzz.meta"))
    let harness = ImportHarness(fixture)
    #expect(try await harness.run().entry(item.id)?.result == .adopted)
    _ = try await harness.checkAdopted(item)
}

@Test func candidateAmbiguous() async throws {
    let fixture = try HyperDMFixture()
    var item = download()
    item.metaDest = "/elsewhere/a.bin"
    item.infix = "one"
    try fixture.write([item])
    item.infix = "two"
    try fixture.writePartial(item)
    let harness = ImportHarness(fixture)
    #expect(try await harness.run().entry(item.id)?.reason == AdoptionRefusal.ambiguous.reason)
}

@Test func differentFinalPathIsOnlyAWarning() async throws {
    let fixture = try HyperDMFixture()
    var item = download()
    item.metaDest = "/elsewhere/a.bin"
    try fixture.write([item])
    let harness = ImportHarness(fixture)
    let entry = try await harness.run().entry(item.id)
    #expect(entry?.result == .adopted && entry?.warnings?.count == 1)
}

@Test func existingPartFileIsKept() async throws {
    let fixture = try HyperDMFixture()
    let item = download()
    try fixture.write([item])
    let taken = fixture.destination.appending(path: "a.bin.macdmpart")
    try Data("mine".utf8).write(to: taken)
    let harness = ImportHarness(fixture)
    try await harness.run()
    #expect(try await harness.checkAdopted(item).partPath == fixture.destinationPath + "/a.bin (1).macdmpart")
    #expect(try Data(contentsOf: taken) == Data("mine".utf8))
}

@Test func nothingIsWrittenInHyperDMsFolder() async throws {
    let base = try HyperDMFixture()
    var fixture = base
    fixture.destination = base.paths.hyperDMDirectory
    let item = download()
    try fixture.write([item])
    let harness = ImportHarness(fixture)
    #expect(try await harness.run().entry(item.id)?.reason == AdoptionRefusal.insideHyperDM.reason)
    #expect(try harness.ownFiles == ["state.json"])
}

/// "Nothing was imported" has to be true of the disk as well.
@Test func aFailedSaveOfTheSettingsLeavesNothingBehind() async throws {
    struct FullDisk: SettingsStoring {
        func load() async throws -> Settings { Settings() }
        func update(_ change: @Sendable (inout Settings) -> Void) async throws -> Settings { throw CocoaError(.fileWriteOutOfSpace) }
    }
    let fixture = try HyperDMFixture()
    var item = download()
    item.etag = "\"v1\""
    item.fields["cookie"] = .string("session=1")
    try fixture.write([item])
    let harness = ImportHarness(fixture, settings: FullDisk())
    var last: ImportEvent?
    for await event in await harness.importer.commit(try await harness.importer.makePlan(), options: ImportOptions()) { last = event }
    guard case .failed(let error) = last else { Issue.record("\(String(describing: last))"); return }
    #expect(error.code == "importFailed")
    #expect(try harness.ownFiles == [])
    #expect(try harness.resume.load(item.id) == nil)
    #expect(try harness.secrets.jobSecrets(item.id).isEmpty)
    #expect(await harness.inserter.jobs.isEmpty)
}
