import Foundation
import MacDMModels
import MacDMStore
import MacDMTestSupport
import Synchronization
import Testing
@testable import MacDMPost

/// The 7-Zip that the app carries, or another with RAR decompression. `scripts/test.sh` sets it from
/// `scripts/build-7zz.sh`. The other tests use Homebrew's, which has none.
private let rarSevenZip = ProcessInfo.processInfo.environment["MACDM_TEST_RAR_7ZZ"].flatMap { $0.isEmpty ? nil : $0 }
private let needsRarSevenZip: ConditionTrait = .enabled(
    if: rarSevenZip != nil, "set MACDM_TEST_RAR_7ZZ to the path of a 7zz that can decompress RAR")
private let needsSevenZip: ConditionTrait = .enabled(if: hasSevenZip, "7zz is not installed at /opt/homebrew/bin/7zz")

/// The archives in Tests/Fixtures/rar. Read in place, never written to.
private enum Fixture {
    static let folder = URL(filePath: #filePath, directoryHint: .notDirectory)
        .deletingLastPathComponent().deletingLastPathComponent().appending(path: "Fixtures/rar", directoryHint: .isDirectory)

    static func url(_ name: String) -> URL { folder.appending(path: name) }

    static let all: [String] = ((try? FileManager.default.contentsOfDirectory(
        atPath: folder.path(percentEncoded: false))) ?? []).filter { $0.hasPrefix("rar") }.sorted()

    /// The file, or all volumes of the set it opens.
    static func parts(_ first: String) -> [String] {
        guard let member = ArchiveSet.identify(fileName: first), member.style == .partNRar else { return [first] }
        return all.filter {
            guard let other = ArchiveSet.identify(fileName: $0) else { return false }
            return other.style == .partNRar && other.base == member.base
        }
    }

    static let encrypted = [
        "rar4_encrypted.rar", "rar4_encrypted_filenames.rar", "rar4_solid_encrypted.rar", "rar4_solid_encrypted_filenames.rar",
        "rar5_encrypted.rar", "rar5_encrypted_filenames.rar", "rar5_solid_encrypted.rar", "rar5_solid_encrypted_filenames.rar",
        "rar_encryption_data.rar", "rar_encryption_header.rar", "rar_encryption_partially.rar",
    ]
    /// Everything not claimed by another list, so that no file is forgotten. Four of them are not
    /// damaged but are read wrongly by bsdtar.
    static let damaged: [String] = {
        let others = Set(RealRar.valid.flatMap { parts($0.name) } + encrypted)
        return all.filter { !others.contains($0) && $0.hasSuffix(".rar") }
    }()
}

extension ArchiveWorld {
    /// Puts a fixture's file or files in the download folder, as finished downloads.
    @discardableResult
    fileprivate func place(fixture first: String) throws -> Job {
        for part in Fixture.parts(first) {
            try FileManager.default.copyItem(at: Fixture.url(part), to: downloads.appending(path: part))
        }
        return job(first)
    }

    /// What is in the folder, in the table's terms.
    fileprivate func items(_ folder: String) async throws -> [RealRar.Item] {
        let root = downloads.appending(path: folder, directoryHint: .isDirectory)
        var items: [RealRar.Item] = []
        for path in try FileManager.default.subpathsOfDirectory(atPath: root.path(percentEncoded: false)) {
            let url = root.appending(path: path)
            let name = path.precomposedStringWithCanonicalMapping
            var info = stat()
            try #require(lstat(url.path(percentEncoded: false), &info) == 0)
            switch info.st_mode & S_IFMT {
            case S_IFDIR:
                #expect(info.st_mode & 0o700 == 0o700, "\(path)")
                items.append(.folder(name))
            case S_IFLNK:
                let target = try FileManager.default.destinationOfSymbolicLink(atPath: url.path(percentEncoded: false))
                items.append(.link(name, target.precomposedStringWithCanonicalMapping))
            default:
                // Whatever the archive said, the owner can open it.
                #expect(info.st_mode & 0o600 == 0o600, "\(path)")
                items.append(.file(name, Int64(info.st_size), try await Checksum.sha256(of: url)))
            }
        }
        return items.sorted { "\($0)" < "\($1)" }
    }

    /// No program started for this test is still there: all of them have its folder in their arguments.
    fileprivate func expectNoProcess(sourceLocation: SourceLocation = #_sourceLocation) async throws {
        let found = try await ProcessRunner.run(ProcessRunner.Request(
            executable: "/usr/bin/pgrep", arguments: ["-lf", temporary.url.lastPathComponent], environment: [:]))
        #expect(found.status == 1, "\(found.text)", sourceLocation: sourceLocation)
    }

    /// 7-Zip behind a script that changes what `l` prints.
    fileprivate func sevenZip(listing: String) throws -> String {
        let script = try write("lister.sh", Data("""
        #!/bin/sh
        case "$1" in
        l) \(listing);;
        *) exec \(sevenZipPath) "$@";;
        esac
        """.utf8)).path(percentEncoded: false)
        chmod(script, 0o755)
        return script
    }
}

/// Runs `work` while its clock moves on by itself, a step whenever something sleeps on it.
private func advancing<Value: Sendable>(_ clock: ManualClock, _ work: @Sendable () async throws -> Value) async rethrows -> Value {
    let driver = Task {
        while !Task.isCancelled {
            if clock.sleeperCount > 0 { await clock.advance(by: .seconds(5)) }
            try? await Task.sleep(for: .milliseconds(20))
        }
    }
    defer { driver.cancel() }
    return try await work()
}

/// Only time that the program itself spent going in circles counts, so a busy Mac changes nothing.
private let quickWatch = ProcessRunner.Watch(processorTime: .milliseconds(500), blocked: .seconds(100_000_000))

private func base(_ name: String) -> String { ArchiveSet.identify(fileName: name)?.base ?? name }

private func sorted(_ items: [RealRar.Item]) -> [RealRar.Item] { items.sorted { "\($0)" < "\($1)" } }

// MARK: Archives that are in order

/// One at a time: these start many unpackers, and other suites run beside them.
@Suite(needsSevenZip, .serialized) struct RealRarTests {
    @Test func theFixturesAreAllThere() {
        #expect(Fixture.all.count == 107)
        #expect(RealRar.valid.count == 30)
        #expect(Fixture.encrypted.allSatisfy(Fixture.all.contains))
        #expect(Fixture.damaged.count == 50)
    }

    @Test(arguments: RealRar.valid.indices)
    func P6_everyValidArchiveComesOutRight(_ index: Int) async throws {
        let archive = RealRar.valid[index]
        let world = try ArchiveWorld()
        let outcome = await Outcome(world.processor().run(try world.place(fixture: archive.name), partPath: ""))
        // Its only checksum is one that bsdtar's output cannot be compared with here.
        let warnings = archive.name == "rar5_blake2.rar"
            ? ["Extracted files whose size is right but whose checksum could not be confirmed: 1."] : []
        #expect(outcome.warnings == warnings, "\(archive.name)")
        #expect(try await world.items(base(archive.name)) == sorted(archive.items), "\(archive.name)")
        #expect(world.listing() == Set(Fixture.parts(archive.name) + [base(archive.name)]), "\(archive.name)")
        #expect(await world.prompt.asked.isEmpty)
        try await world.expectNoProcess()
    }

    @Test(needsRarSevenZip, arguments: RealRar.forSevenZip.indices)
    func P6_everyValidArchiveComesOutRightWithSevenZipAlone(_ index: Int) async throws {
        let archive = RealRar.forSevenZip[index]
        var world = try ArchiveWorld()
        world.tools.paths = [.sevenZip: try #require(rarSevenZip)]
        let outcome = await Outcome(world.processor().run(try world.place(fixture: archive.name), partPath: ""))
        // 7-Zip leaves links out, and says nothing of it.
        let links = archive.items.count { if case .link = $0 { true } else { false } }
        #expect(outcome.warnings == (links > 0 ? ["Links in the archive that were left out: \(links)."] : []), "\(archive.name)")
        #expect(outcome.job?.extraction?.problem == outcome.warnings.first, "\(archive.name)")
        let expected = archive.items.filter { if case .link = $0 { false } else { true } }
        #expect(try await world.items(base(archive.name)) == sorted(expected), "\(archive.name)")
    }

    @Test(arguments: ["rar_multivolume.part0001.rar", "rar5_multiarchive.part01.rar", "rar5_multiarchive_solid.part01.rar"])
    func P6_aRealSetArrivesInAnyOrder(_ first: String) async throws {
        let world = try ArchiveWorld()
        let parts = Fixture.parts(first)
        let processor = world.processor()
        let jobs = world.set(parts)
        // Always the same disorder: from the middle outwards, so that neither end comes last.
        let order = jobs.indices.sorted { ($0 * 5 + 2) % 9 < ($1 * 5 + 2) % 9 }
        #expect(order != Array(jobs.indices))
        for (count, index) in order.enumerated() {
            #expect(!world.listing().contains(base(first)))
            let outcome = try await world.finish(jobs[index], from: Fixture.url(parts[index]), on: processor)
            #expect(outcome.warnings.isEmpty)
            #expect(world.listing().count == count + (count == order.count - 1 ? 2 : 1))
        }
        let expected = try #require(RealRar.valid.first { $0.name == first })
        #expect(try await world.items(base(first)) == sorted(expected.items))
        #expect(world.listing() == Set(parts + [base(first)]))
    }

    @Test(arguments: [("rar_multivolume.part0001.rar", 2), ("rar5_multiarchive.part01.rar", 5),
                      ("rar5_multiarchive_solid.part01.rar", 3)])
    func P7_aRealSetWithoutAMiddlePart(_ first: String, missing: Int) async throws {
        var world = try ArchiveWorld()
        world.settings.afterExtract = .trash
        let parts = Fixture.parts(first)
        let processor = world.processor()
        let jobs = world.set(parts)
        var present = jobs
        let absent = present.remove(at: missing - 1)
        // As if the owner had not added it yet.
        world.jobs.put({ var job = absent; job.archiveSetID = nil; return job }())
        var last: Outcome?
        for job in present { last = try await world.finish(job, from: Fixture.url(job.name), on: processor) }
        #expect(last?.warnings == ["“\(first)” is incomplete: missing part \(missing)."])
        #expect(world.listing() == Set(present.map(\.name)))
        #expect(world.trash.contents.isEmpty)

        world.jobs.put(absent)
        try await world.finish(absent, from: Fixture.url(absent.name), on: processor)
        #expect(world.listing() == [base(first)])
        #expect(world.trash.contents.count == parts.count)
    }

    @Test(arguments: ["rar_multivolume.part0001.rar", "rar5_multiarchive.part01.rar", "rar5_multiarchive_solid.part01.rar"])
    func P7_aRealSetWithoutItsLastPart(_ first: String) async throws {
        let world = try ArchiveWorld()
        let parts = Fixture.parts(first)
        for part in parts.dropLast() {
            try FileManager.default.copyItem(at: Fixture.url(part), to: world.downloads.appending(path: part))
        }
        let outcome = await Outcome(world.processor().run(world.job(first), partPath: ""))
        #expect(outcome.warnings == ["“\(first)” is incomplete: missing part \(parts.count)."])
        #expect(world.listing() == Set(parts.dropLast()))
    }

    /// The same volumes under the older names. RAR5 volumes do not say how they are named. RAR4
    /// volumes do, in one bit of the main header, which is cleared here and its checksum redone; all
    /// else is as RAR wrote it.
    @Test(arguments: ["rar_multivolume.part0001.rar", "rar5_multiarchive.part01.rar", "rar5_multiarchive_solid.part01.rar"])
    func P6_realVolumesUnderOldStyleNames(_ first: String) async throws {
        let world = try ArchiveWorld()
        let parts = Fixture.parts(first)
        let names = ["Old Set.rar"] + (0..<(parts.count - 1)).map { String(format: "Old Set.r%02d", $0) }
        let processor = world.processor()
        let jobs = world.set(names)
        for index in jobs.indices.reversed() {
            var data = [UInt8](try Data(contentsOf: Fixture.url(parts[index])))
            if first.hasPrefix("rar_") {
                try #require(data[9] == 0x73 && data[10] & 0x10 != 0 && data[12] == 13)
                data[10] &= ~0x10
                let sum = RarVerification.crc32(Data(data[9..<20]))
                data[7] = UInt8(sum & 0xff)
                data[8] = UInt8(sum >> 8 & 0xff)
            }
            let outcome = try await world.finish(jobs[index], from: try world.write(names[index], Data(data)), on: processor)
            #expect(outcome.warnings.isEmpty)
        }
        let expected = try #require(RealRar.valid.first { $0.name == first })
        #expect(try await world.items("Old Set") == sorted(expected.items))
        #expect(world.listing() == Set(names + ["Old Set"]))
    }

    @Test func datesComeFromTheArchive() async throws {
        let world = try ArchiveWorld()
        _ = await Outcome(world.processor().run(try world.place(fixture: "rar5_hardlink.rar"), partPath: ""))
        _ = await Outcome(world.processor().run(try world.place(fixture: "rar5_multiple_files.rar"), partPath: ""))
        func date(_ path: String) throws -> Int {
            var info = stat()
            try #require(stat(world.downloads.appending(path: path).path(percentEncoded: false), &info) == 0)
            return info.st_mtimespec.tv_sec
        }
        // One by 7-Zip, one by bsdtar.
        #expect(try date("rar5_hardlink/file.txt") == 1_555_533_112)
        #expect(try date("rar5_multiple_files/test1.bin") == 1_538_023_271)
    }

    @Test func aSelfExtractingArchiveIsLeftAlone() async throws {
        for name in ["rar_sfx.exe", "rar5_sfx.exe"] {
            let world = try ArchiveWorld()
            let outcome = await Outcome(world.processor().run(try world.place(fixture: name), partPath: ""))
            #expect(outcome.stages.isEmpty && outcome.warnings.isEmpty)
            #expect(world.listing() == [name])
        }
    }

    @Test func anAdoptedSetIsTestedWithoutWritingAnything() async throws {
        for (name, verification) in [
            ("rar5_multiarchive_solid.part01.rar", VerificationState.passed), ("rar_compress_best.rar", .passed),
            ("rar5_blake2.rar", .none), ("rar5_solid_window_history.rar", .none),
        ] {
            var world = try ArchiveWorld()
            world.settings.autoExtract = false
            var job = try world.place(fixture: name)
            job.origin = .hyperDM(adopted: true)
            let before = world.everything()
            let outcome = await Outcome(world.processor().run(job, partPath: ""))
            #expect(outcome.job?.verification == verification, "\(name)")
            #expect(outcome.warnings.isEmpty == (verification == .passed), "\(name)")
            #expect(world.everything() == before)
        }
    }

    // MARK: Passwords

    @Test(arguments: Fixture.encrypted)
    func P8_withoutRarSupportAPasswordIsNotAskedFor(_ name: String) async throws {
        var world = try ArchiveWorld()
        world.prompt = PasswordPrompt(["password"])
        let outcome = await Outcome(world.processor().run(try world.place(fixture: name), partPath: ""))
        #expect(outcome.warnings.count == 1)
        #expect(outcome.warnings.first?.hasPrefix("“\(name)” is protected with a password and was not extracted.") == true)
        #expect(outcome.warnings.first?.contains("MacDM’s own 7-Zip is missing") == true)
        #expect(await world.prompt.asked.isEmpty)
        #expect(world.listing() == [name])
    }

    @Test(needsRarSevenZip, arguments: Fixture.encrypted)
    func P8_withRarSupportWrongThenRight(_ name: String) async throws {
        var world = try ArchiveWorld()
        world.tools.paths = [.sevenZip: try #require(rarSevenZip)]
        world.prompt = PasswordPrompt(["nope", name.hasPrefix("rar_") ? "12345678" : "password"])
        let outcome = await Outcome(world.processor().run(try world.place(fixture: name), partPath: ""))
        #expect(await world.prompt.asked.prefix(2) == [false, true])
        if ["rar4_encrypted.rar", "rar5_encrypted.rar"].contains(name) {
            // `d.txt` has another password, `password2`, so no single one opens everything.
            #expect(outcome.warnings == ["“\(name)” needs a password and was not extracted."])
            #expect(world.listing() == [name])
            return
        }
        #expect(outcome.warnings.isEmpty)
        #expect(await world.prompt.asked.count == 2)
        if name.hasPrefix("rar_") {
            #expect(world.listing(base(name)) == ["foo.txt", "bar.txt"])
            #expect(world.read(base(name) + "/foo.txt").map(RarVerification.crc32) == 0xA6AD_865C)
        } else {
            #expect(world.listing(base(name)) == ["a.txt", "b.txt", "c.txt", "d.txt"])
            for letter in ["a", "b", "c", "d"] {
                #expect(world.read("\(base(name))/\(letter).txt") == Data("This is from \(letter).txt".utf8))
            }
        }
        try await world.expectNoProcess()
    }

    // MARK: Archives that are not in order

    /// No file of the folder may do more than leave a warning. What was unpacked before the damage
    /// showed is kept under a name that says it is not everything: only the owner discards.
    @Test(arguments: Fixture.damaged)
    func aDamagedArchiveIsNotGivenItsName(_ name: String) async throws {
        var world = try ArchiveWorld()
        world.settings.afterExtract = .trash
        let clock = ManualClock()
        world.clock = clock
        // Asked beforehand, since the clock below runs fast.
        _ = await SevenZipCapability.shared.unpacksRar(Extractor(kind: .sevenZip, path: sevenZipPath, clock: ContinuousClock()))
        let job = try world.place(fixture: name)
        let processor = world.processor(rarWatch: quickWatch)
        let outcome = await advancing(clock) { await Outcome(processor.run(job, partPath: "")) }
        #expect(outcome.job != nil)
        #expect(outcome.warnings.count == 1, "\(outcome.warnings)")
        let unfinished = base(name) + ArchiveExtraction.unfinishedSuffix
        #expect(world.listing().subtracting([unfinished]) == [name])
        // Said where it is, when there is something.
        #expect(world.listing().contains(unfinished) == (outcome.warnings.first?.contains("“\(unfinished)”") == true))
        #expect(world.trash.contents.isEmpty)
        #expect(await world.prompt.asked.isEmpty)
        try await world.expectNoProcess()
    }

    @Test(needsRarSevenZip, arguments: Fixture.damaged.filter { name in
        !RealRar.onlyWithSevenZip.contains { $0.name == name }
    } + RealRar.onlyWithBsdtar)
    func aDamagedArchiveLeavesNothingBehindWithSevenZip(_ name: String) async throws {
        var world = try ArchiveWorld()
        world.settings.afterExtract = .trash
        let tool = try #require(rarSevenZip)
        world.tools.paths = [.sevenZip: tool]
        let clock = ManualClock()
        world.clock = clock
        _ = await SevenZipCapability.shared.unpacksRar(Extractor(kind: .sevenZip, path: tool, clock: ContinuousClock()))
        let job = try world.place(fixture: name)
        let processor = world.processor(rarWatch: quickWatch)
        let outcome = await advancing(clock) { await Outcome(processor.run(job, partPath: "")) }
        #expect(outcome.warnings.count == 1, "\(outcome.warnings)")
        #expect(world.listing() == [name])
        #expect(world.trash.contents.isEmpty)
        try await world.expectNoProcess()
    }

    @Test func aSevenZipThatGoesInCirclesIsStopped() async throws {
        var world = try ArchiveWorld()
        let clock = ManualClock()
        world.clock = clock
        let script = try world.write("stuck.sh", Data("""
        #!/bin/sh
        case "$1" in
        i) printf 'Codecs:\\n  D 40303 Rar3\\n  D 40305 Rar5\\n';;
        l) printf -- '----------\\nPath = a\\nSize = 1\\n';;
        t) while :; do :; done;;
        esac
        """.utf8)).path(percentEncoded: false)
        chmod(script, 0o755)
        world.tools.paths[.sevenZip] = script
        _ = await SevenZipCapability.shared.unpacksRar(Extractor(kind: .sevenZip, path: script, clock: ContinuousClock()))
        let job = try world.place(fixture: "rar5_compressed.rar")
        let processor = world.processor(rarWatch: quickWatch)
        let outcome = await advancing(clock) { await Outcome(processor.run(job, partPath: "")) }
        #expect(outcome.warnings == ["“rar5_compressed.rar” is damaged and was not extracted."])
        #expect(world.listing() == ["rar5_compressed.rar"])
        try await world.expectNoProcess()
    }

    /// bsdtar never finishes with these. 7-Zip refuses to list them, so its listing is made up here to
    /// let them through.
    @Test(arguments: ["rar5_dirdata.rar", "rar5_bad_window_sz_in_mltarc_file.rar", "rar5_loop_bug.rar"])
    func anUnpackerThatGoesInCirclesIsStopped(_ name: String) async throws {
        var world = try ArchiveWorld()
        let clock = ManualClock()
        world.clock = clock
        let script = try world.sevenZip(
            listing: "printf -- '----------\\nPath = a\\nSize = 196608\\nMethod = v6:m3:128K\\nCRC = 00000001\\n'")
        world.tools.paths[.sevenZip] = script
        _ = await SevenZipCapability.shared.unpacksRar(Extractor(kind: .sevenZip, path: script, clock: ContinuousClock()))
        let job = try world.place(fixture: name)
        let processor = world.processor(rarWatch: quickWatch)
        let outcome = await advancing(clock) { await Outcome(processor.run(job, partPath: "")) }
        #expect(outcome.warnings.count == 1)
        #expect(outcome.warnings.first?.contains("could not be unpacked correctly") == true)
        #expect(world.listing().subtracting([base(name) + ArchiveExtraction.unfinishedSuffix]) == [name])
        try await world.expectNoProcess()
    }

    @Test func cancellingStopsBsdtarAndRemovesWhatItMade() async throws {
        var world = try ArchiveWorld()
        world.tools.paths[.sevenZip] = try world.sevenZip(
            listing: "printf -- '----------\\nPath = a\\nSize = 196608\\nMethod = v6:m3:128K\\nCRC = 00000001\\n'")
        let job = try world.place(fixture: "rar5_loop_bug.rar")
        let processor = world.processor()
        var last: PostEvent?
        for await event in processor.run(job, partPath: "") {
            last = event
            if case .fraction = event { await processor.cancel(job.id) }
        }
        #expect(Outcome.code(last) == "cancelled")
        #expect(world.listing() == ["rar5_loop_bug.rar"])
        try await world.expectNoProcess()
    }

    /// bsdtar ends without an error each time; only the comparison with the listing notices.
    @Test(arguments: [
        "s/^CRC = ./CRC = 0/", "s/^Size = 4096/Size = 4095/", "s/^Path = test1.bin/Path = test9.bin/",
        "s/^Path = test1.bin/Path = test2.bin/",
    ])
    func aResultThatDiffersFromTheListingIsNotKept(_ change: String) async throws {
        var world = try ArchiveWorld()
        world.settings.afterExtract = .trash
        world.tools.paths[.sevenZip] = try world.sevenZip(listing: "\(sevenZipPath) \"$@\" | /usr/bin/sed '\(change)'")
        let name = "rar5_multiple_files.rar"
        let outcome = await Outcome(world.processor().run(try world.place(fixture: name), partPath: ""))
        #expect(outcome.warnings.count == 1)
        #expect(world.listing() == [name])
        #expect(world.trash.contents.isEmpty)
    }

    @Test func theOriginalsGoToTheTrashOnlyWhenEverythingWasConfirmed() async throws {
        for (name, isTrashed) in [("rar5_solid.rar", true), ("rar5_blake2.rar", false), ("rar5_solid_window_shrink.rar", false)] {
            var world = try ArchiveWorld()
            world.settings.afterExtract = .trash
            _ = await Outcome(world.processor().run(try world.place(fixture: name), partPath: ""))
            #expect(world.listing().contains(name) != isTrashed, "\(name)")
            #expect(world.trash.contents.count == (isTrashed ? 1 : 0), "\(name)")
        }
    }

    /// bsdtar knows RAR5 dictionaries of up to 64 MB. No fixture has a larger one, so one real archive
    /// is made to announce 128 MB, with the header's checksum redone.
    @Test func aDictionaryTooLargeForBsdtarIsNotCalledDamage() async throws {
        let world = try ArchiveWorld()
        var data = [UInt8](try Data(contentsOf: Fixture.url("rar5_compressed.rar")))
        try #require(data[28] == 0x26 && data[45] == 0x05)
        data[45] = 0x55
        let sum = RarVerification.crc32(Data(data[28..<67]))
        for index in 0..<4 { data[24 + index] = UInt8(truncatingIfNeeded: sum >> (8 * index)) }
        try Data(data).write(to: world.downloads.appending(path: "large.rar"))
        let outcome = await Outcome(world.processor().run(world.job("large.rar"), partPath: ""))
        #expect(outcome.warnings.count == 1)
        #expect(outcome.warnings.first?.contains("uses a RAR feature that macOS cannot unpack") == true, "\(outcome.warnings)")
        #expect(world.listing() == ["large.rar"])
    }

    @Test func aFailedManualExtractionSaysWhy() async throws {
        let world = try ArchiveWorld()
        let locked = await Outcome(world.processor().extract(try world.place(fixture: "rar5_encrypted.rar")))
        #expect(locked.error?.message.contains("MacDM’s own 7-Zip is missing") == true)
        let wrong = await Outcome(world.processor().extract(try world.place(fixture: "rar5_solid_window_history.rar")))
        #expect(wrong.error?.message.contains("could not be unpacked correctly") == true)
    }
}

// MARK: The parts

@Suite struct RarSupportTests {
    private static let without = """
    Formats:
       ...F..................  Rar      rar r00       R a r ! 1A 07 00
       ...F..................  Rar5     rar r00       R a r ! 1A 07 01 00

    Codecs:
        ED         0 Copy
        ED     30401 PPMD

    Hashers:
          4        1 CRC32
    """

    @Test func theCodecsDecideNotTheFormats() {
        #expect(!SevenZipCapability.listsRarCodecs(Self.without))
        #expect(!SevenZipCapability.listsRarCodecs(""))
        let with = Self.without.replacing("    ED     30401 PPMD", with: """
            ED     30401 PPMD
             D     40301 Rar1
             D     40302 Rar2
             D     40303 Rar3
             D     40305 Rar5
        """)
        #expect(SevenZipCapability.listsRarCodecs(with))
        #expect(!SevenZipCapability.listsRarCodecs(with.replacing("     D     40305 Rar5\n", with: "")))
    }

    private func script(_ world: ArchiveWorld, _ name: String, _ body: String) throws -> Extractor {
        let path = try world.write(name, Data("#!/bin/sh\n\(body)\n".utf8)).path(percentEncoded: false)
        chmod(path, 0o755)
        return Extractor(kind: .sevenZip, path: path, clock: ContinuousClock())
    }

    private static let yes = "printf 'Codecs:\\n  D 40303 Rar3\\n  D 40305 Rar5\\n'"

    @Test func aToolIsAskedOnceAndOneThatCannotAnswerCountsAsWithout() async throws {
        let world = try ArchiveWorld()
        let capability = SevenZipCapability()
        let able = try script(world, "able", Self.yes)
        #expect(await capability.unpacksRar(able))
        // Changed behind its back in a way that does not show: the first answer is remembered.
        var before = stat()
        try #require(stat(able.path, &before) == 0)
        let handle = try FileHandle(forWritingTo: URL(filePath: able.path))
        try handle.seek(toOffset: 10)
        try handle.write(contentsOf: Data("exit 3 #".utf8))
        try handle.close()
        let times = [before.st_atimespec, before.st_mtimespec]
        try #require(utimensat(AT_FDCWD, able.path, times, 0) == 0)
        #expect(await capability.unpacksRar(able))
        #expect(await !SevenZipCapability().unpacksRar(able))
        #expect(await !capability.unpacksRar(try script(world, "broken", "exit 3")))
        #expect(await !capability.unpacksRar(Extractor(kind: .sevenZip, path: "/nowhere/7zz", clock: ContinuousClock())))
        // Replaced by another copy, it is asked again.
        try FileManager.default.removeItem(atPath: able.path)
        #expect(await !capability.unpacksRar(try script(world, "able", "echo nothing at all")))
    }

    private struct Places: ToolLocating {
        var first: String?
        var other: String?
        var unar: String?
        func locate(_ tool: ExternalTool, preferredPath: String?) async -> ToolLocation? {
            switch tool {
            case .sevenZip: (preferredPath != nil && preferredPath == other ? other : first).map { ToolLocation(path: $0) }
            case .unar: unar.map { ToolLocation(path: $0) }
            default: nil
            }
        }
    }

    @Test func theOrderOfTools() async throws {
        let world = try ArchiveWorld()
        let able = try script(world, "able", Self.yes).path, plain = try script(world, "plain", "exit 0").path
        func choose(_ tools: Places) async -> Extractor? {
            await Extractor.chooseForRar(tools: tools, clock: ContinuousClock(), places: [plain, able])
        }
        var chosen = await choose(Places(first: able, unar: "/u"))
        #expect(chosen?.path == able && chosen?.unpacksRar == true)
        // A second 7-Zip that can is preferred to the first that cannot.
        chosen = await choose(Places(first: plain, other: able, unar: "/u"))
        #expect(chosen?.path == able && chosen?.unpacksRar == true)
        #expect(await choose(Places(first: plain, unar: "/u"))?.kind == .unar)
        chosen = await choose(Places(first: plain))
        #expect(chosen?.path == plain && chosen?.unpacksRar == false)
        #expect(await choose(Places()) == nil)
    }

    @Test func thePlanFollowsTheListing() {
        func entry(_ method: String, encrypted: Bool = false, link: Bool = false, copy: Bool = false) -> ArchiveEntry {
            ArchiveEntry(path: "a", size: link ? 0 : 5, isSymbolicLink: link, isEncrypted: encrypted, method: method, isFileCopy: copy)
        }
        #expect(RarPlan([entry("m0:17"), entry("v6:m0:128K")]) == .sevenZip)
        #expect(RarPlan([entry("v6:m0:128K AES:15", encrypted: true)]) == .sevenZip)
        #expect(RarPlan([entry("m0:17"), entry("m0:17", link: true)]) == .bsdtar)
        #expect(RarPlan([entry("m0:17"), entry("m5:22")]) == .bsdtar)
        #expect(RarPlan([entry("m0:17"), entry("m5:22", encrypted: true)]) == .needsRarSevenZip(.password))
        #expect(RarPlan([entry("v6:m3:1M"), entry("v6:m0", copy: true)]) == .needsRarSevenZip(.method))
    }

    @Test func unsupportedMethodIsNotCalledDamage() throws {
        let result = ProcessRunner.Result(
            status: 2, output: Data("ERROR: Unsupported Method : a.txt\n".utf8), truncated: false, timedOut: false, inputFailed: false)
        let source = try #require(ArchiveSource.locate(URL(filePath: "/nowhere/a.zip")))
        #expect(Extractor.failure(result, source) == .unsupportedMethod)
    }

    // MARK: Verification

    @Test func namesTheDiskCannotTellApartAreNoticed() throws {
        let world = try ArchiveWorld()
        let one = Data("one".utf8)
        try world.write("caf\u{e9}", one)
        let root = world.work.path(percentEncoded: false)
        func entry(_ path: String) -> ArchiveEntry { ArchiveEntry(path: path, size: 3, crc: RarVerification.crc32(one)) }
        func check(_ entries: [ArchiveEntry]) throws -> RarVerification.Verdict {
            try RarVerification.check(root, entries, progress: { _ in })
        }
        #expect(try check([entry("caf\u{e9}")]) == .correct(unchecked: 0))
        // Listed in the other Unicode form, it is the same file.
        #expect(try check([entry("cafe\u{301}")]) == .correct(unchecked: 0))
        #expect(try check([entry("caf\u{e9}"), entry("cafe\u{301}")]) == .collision)
        try world.write("more", Data())
        #expect(try check([entry("caf\u{e9}")]) == .wrong)
    }

    @Test func aStreamIsCheckedAcrossItsPieces() {
        let first = Data("hello".utf8), second = Data("world!".utf8)
        let entries = [
            ArchiveEntry(path: "d", isFolder: true), ArchiveEntry(path: "a", size: 5, crc: RarVerification.crc32(first)),
            ArchiveEntry(path: "h", size: 5, hardLinkTarget: "a"), ArchiveEntry(path: "empty", crc: 0),
            ArchiveEntry(path: "b", size: 6), ArchiveEntry(path: "l", size: 2, isSymbolicLink: true, linkTarget: "ab", crc: 7),
        ]
        let link = Data(count: 2)
        func run(_ data: Data, step: Int) -> Int? {
            var stream = RarVerification.Stream(entries)
            for start in stride(from: 0, to: data.count, by: step) { stream.take(Data(data[start..<min(start + step, data.count)])) }
            return stream.finish()
        }
        for step in [1, 4, 7, 100] {
            #expect(run(first + second + link, step: step) == 1)
            #expect(run(first + second + link + Data([0]), step: step) == nil)
            #expect(run(first + second + link.dropLast(), step: step) == nil)
            #expect(run(Data("jello".utf8) + second + link, step: step) == nil)
        }
    }

    @Test func filesWithoutPermissionsBecomeReadable() throws {
        let world = try ArchiveWorld()
        let file = try world.write("in/locked", Data("x".utf8)).path(percentEncoded: false)
        let folder = world.work.appending(path: "in").path(percentEncoded: false)
        chmod(file, 0)
        chmod(folder, 0)
        #expect(ExtractedTree.secure(world.work, quarantine: nil))
        #expect(world.work.appending(path: "in/locked").path(percentEncoded: false) == file)
        #expect(try Data(contentsOf: URL(filePath: file)) == Data("x".utf8))
    }

    // MARK: Feeding and watching a program

    @Test func filesAreJoinedOnStandardInput() async throws {
        let world = try ArchiveWorld()
        let parts = [world.data(300_000, seed: 1), Data(), world.data(70_001, seed: 2)]
        let files = try parts.enumerated().map { try world.write("p\($0)", $1).path(percentEncoded: false) }
        let taken = Mutex<Int64>(0)
        var request = ProcessRunner.Request(executable: "/bin/cat", arguments: [], environment: [:])
        request.inputFiles = files
        request.onInput = { count in taken.withLock { $0 = count } }
        let result = try await ProcessRunner.run(request, outputLimit: 1 << 20)
        #expect(result.status == 0 && !result.inputFailed)
        #expect(result.output == parts.reduce(Data(), +))
        #expect(taken.withLock { $0 } == 370_001)

        request.inputFiles = [files[0], "/dev/zero"]
        #expect(try await ProcessRunner.run(request, outputLimit: 1 << 20).inputFailed)
        // A program that does not read to the end is no problem.
        request.executable = "/usr/bin/true"
        request.inputFiles = files
        #expect(try await ProcessRunner.run(request).status == 0)
    }

    @Test func aProgramThatWaitsForeverIsStoppedAfterTenMinutes() async throws {
        let clock = ManualClock()
        let start = clock.now
        var request = ProcessRunner.Request(executable: "/bin/sleep", arguments: ["100000"], environment: [:])
        request.watch = ProcessRunner.Watch()
        let running = request
        let result = try await advancing(clock) { try await ProcessRunner.run(running, clock: clock) }
        #expect(result.timedOut && result.status == 128 + SIGTERM)
        #expect(start.duration(to: clock.now) >= .seconds(600))
    }

    @Test func aProgramThatWritesTooMuchIsStopped() async throws {
        let world = try ArchiveWorld()
        let clock = ManualClock()
        var request = ProcessRunner.Request(
            executable: "/bin/sh", arguments: ["-c", "while :; do echo 0123456789abcdef; done > grown"], environment: [:],
            directory: world.work.path(percentEncoded: false))
        request.watch = ProcessRunner.Watch(blocked: .seconds(100_000_000), writeLimit: 200_000)
        let running = request
        let result = try await advancing(clock) { try await ProcessRunner.run(running, clock: clock) }
        #expect(result.timedOut)
        #expect(Extractor.writeLimit([ArchiveEntry(path: "a", size: .max)]) == .max)
        #expect(Extractor.writeLimit([ArchiveEntry(path: "a", size: 800)]) == 64 * 1024 * 1024 + 16_384 + 900)
    }
}
