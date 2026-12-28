import CryptoKit
import Foundation
import Synchronization
import MacDMModels
import MacDMTestSupport
import Testing
@testable import MacDMPost

private let needsSevenZip: ConditionTrait = .enabled(if: hasSevenZip, "7zz is not installed at /opt/homebrew/bin/7zz")

@Suite struct ArchiveNameTests {
    @Test(arguments: [
        ("a.part1.rar", "a", 1, ArchiveSet.Style.partNRar), ("a.part01.rar", "a", 1, .partNRar),
        ("a.part001.rar", "a", 1, .partNRar), ("a.part12.rar", "a", 12, .partNRar),
        ("A.PART2.RAR", "A", 2, .partNRar), ("a.b.part9999.rar", "a.b", 9999, .partNRar),
        ("a.rar", "a", 0, .rNN), ("a.r00", "a", 1, .rNN), ("a.r01", "a", 2, .rNN), ("a.r99", "a", 100, .rNN),
        ("a.r100", "a", 101, .rNN), ("A.R05", "A", 6, .rNN), ("show.part.rar", "show.part", 0, .rNN),
        ("a.part12345.rar", "a.part12345", 0, .rNN), ("a.partx.rar", "a.partx", 0, .rNN),
        ("a.7z.001", "a.7z", 1, .sevenZipNNN), ("a.7Z.002", "a.7Z", 2, .sevenZipNNN),
        ("a.7z.999", "a.7z", 999, .sevenZipNNN), ("a.zip.001", "a.zip", 1, .zipNNN),
        ("a.ZIP.010", "a.ZIP", 10, .zipNNN), ("a.z01", "a", 1, .zNN), ("a.z99", "a", 99, .zNN),
        ("a.Z02", "a", 2, .zNN), ("a.zip", "a", ArchiveSet.lastIndex, .zNN), ("a.001", "a", 1, .genericSplit),
        ("a.mkv.002", "a.mkv", 2, .genericSplit),
    ])
    func P5_volumes(_ name: String, base: String, index: Int, style: ArchiveSet.Style) throws {
        let member = try #require(ArchiveSet.identify(fileName: name))
        #expect(member.base == base)
        #expect(member.index == index)
        #expect(member.style == style)
        #expect(ArchiveSource.isArchive(name) == (style != .genericSplit))
    }

    @Test(arguments: [
        "a.mp4", "a", "rar", ".rar", ".zip", "a.", "a.r0", "a.r0000", "a.rxx", "a.z1", "a.z100", "a.01", "a.0001",
        "a.rar.txt", "a.zip.part", "a.iso", "a.dmg", "a.pkg", "a.gz", "a.part1.rar.macdmpart",
    ])
    func P5_notVolumes(_ name: String) {
        #expect(ArchiveSet.identify(fileName: name) == nil || ArchiveSet.identify(fileName: name)?.style == .genericSplit)
        #expect(!ArchiveSource.isArchive(name))
    }

    @Test(arguments: ["a.tar", "a.tar.gz", "a.tgz", "a.tar.bz2", "a.tar.xz", "a.txz", "a.tar.zst", "a.7z", "A.TAR.GZ"])
    func P5_singleArchives(_ name: String) throws {
        #expect(ArchiveSource.isArchive(name))
        let source = try #require(ArchiveSource.locate(URL(filePath: "/nowhere/\(name)")))
        #expect(source.style == nil)
        #expect(source.base.lowercased() == "a")
    }

    @Test func P5_theVolumesOnDiskAreGathered() throws {
        let temporary = try TemporaryDirectory()
        func make(_ names: [String]) throws -> URL {
            let folder = temporary.url.appending(path: UUID().uuidString, directoryHint: .isDirectory)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            for name in names { try Data().write(to: folder.appending(path: name)) }
            return folder
        }
        func locate(_ names: [String], _ one: String) throws -> ArchiveSource {
            try #require(ArchiveSource.locate(try make(names).appending(path: one)))
        }
        var source = try locate(["x.part2.rar", "x.part1.rar", "X.part3.rar", "y.part4.rar", "x.part4.rar.macdmpart"], "x.part2.rar")
        #expect(source.first.lastPathComponent == "x.part1.rar")
        #expect(source.volumes.map(\.lastPathComponent) == ["x.part1.rar", "x.part2.rar", "X.part3.rar"])
        #expect(source.missingPart == nil && source.base == "x")

        #expect(try locate(["x.part1.rar", "x.part3.rar"], "x.part3.rar").missingPart == 2)
        #expect(try locate(["x.part2.rar"], "x.part2.rar").missingPart == 1)
        #expect(try locate(["x.r00", "x.r01"], "x.r01").missingPart == 1)
        source = try locate(["x.rar", "x.r00", "x.r01"], "x.r00")
        #expect(source.first.lastPathComponent == "x.rar" && source.missingPart == nil)
        source = try locate(["x.zip", "x.z01", "x.z02"], "x.z01")
        #expect(source.first.lastPathComponent == "x.zip" && source.volumes.count == 3 && source.missingPart == nil)
        #expect(try locate(["x.z01", "x.z02"], "x.z02").missingPart == 3)
        #expect(try locate(["x.zip", "x.z02"], "x.zip").missingPart == 1)
        #expect(try locate(["x.zip"], "x.zip").style == nil)
        #expect(try locate(["x.rar"], "x.rar").style == nil)
        source = try locate(["x.7z.001", "x.7z.002"], "x.7z.002")
        #expect(source.base == "x" && source.format == .sevenZip && source.first.lastPathComponent == "x.7z.001")
    }
}

@Suite(needsSevenZip) struct ExtractionTests {
    private func sevenZipSet(_ world: ArchiveWorld) async throws -> (content: Data, parts: [URL]) {
        let content = world.data(2_500_000)
        try world.write("movie.bin", content)
        try await world.sevenZip(["a", "-mx0", "-v1m", "set.7z", "movie.bin"])
        return (content, (1...3).map { world.work.appending(path: "set.7z.00\($0)") })
    }

    @Test func P6_aSetIsExtractedOnceAfterTheLastPart() async throws {
        let world = try ArchiveWorld()
        let (content, parts) = try await sevenZipSet(world)
        let processor = world.processor()
        var extractions = processor.extractions().makeAsyncIterator()
        let jobs = world.set(parts.map(\.lastPathComponent))

        // Out of order: the middle one last.
        #expect(try await world.finish(jobs[0], from: parts[0], on: processor).warnings.isEmpty)
        #expect(try await world.finish(jobs[2], from: parts[2], on: processor).warnings.isEmpty)
        #expect(world.listing() == ["set.7z.001", "set.7z.003"])
        let last = try await world.finish(jobs[1], from: parts[1], on: processor)

        #expect(last.warnings.isEmpty)
        #expect(world.read("set/movie.bin") == content)
        #expect(world.listing() == ["set.7z.001", "set.7z.002", "set.7z.003", "set"])
        let event = await extractions.next()
        #expect(event?.folder.lastPathComponent == "set")
        #expect(event?.setID == jobs[0].archiveSetID)

        // Running a member again does not extract the same files a second time.
        _ = try await world.finish(jobs[0], on: processor)
        #expect(!world.listing().contains("set (1)"))
    }

    @Test(arguments: [["m.part1.rar", "m.part2.rar", "m.part3.rar"], ["m.rar", "m.r00", "m.r01"]])
    func P6_rarSetsOfBothNamings(_ names: [String]) async throws {
        let world = try ArchiveWorld()
        let content = world.data(3_000)
        let volumes = Rar5.volumes("inner.bin", content, count: 3)
        let processor = world.processor()
        let jobs = world.set(names)
        for (index, job) in jobs.enumerated() {
            let file = try world.write(names[index], volumes[index])
            #expect(try await world.finish(job, from: file, on: processor).warnings.isEmpty)
        }
        #expect(world.read("m/inner.bin") == content)
        #expect(world.listing() == Set(names + ["m"]))
    }

    @Test func P6_membersThatFinishTogetherExtractOnce() async throws {
        let world = try ArchiveWorld()
        let (content, parts) = try await sevenZipSet(world)
        let processor = world.processor()
        let jobs = world.set(parts.map(\.lastPathComponent))
        try await withThrowingTaskGroup(of: Void.self) { group in
            for (job, part) in zip(jobs, parts) {
                group.addTask { _ = try await world.finish(job, from: part, on: processor) }
            }
            try await group.waitForAll()
        }
        #expect(world.listing() == ["set.7z.001", "set.7z.002", "set.7z.003", "set"])
        #expect(world.read("set/movie.bin") == content)
    }

    @Test func P6_aSetBeingAddedIsGivenTenSeconds() async throws {
        var world = try ArchiveWorld()
        let clock = ManualClock()
        world.clock = clock
        let parts = Rar5.volumes("inner.bin", world.data(10), count: 2)
        var jobs = world.set(["n.part1.rar", "n.part2.rar"])
        jobs[1].status = .completed
        world.jobs.put(jobs[1])
        try parts[1].write(to: world.downloads.appending(path: "n.part2.rar"))
        try parts[0].write(to: world.downloads.appending(path: "n.part1.rar"))
        var job = jobs[0]
        job.status = .processing
        // The date stands still, so a slow machine cannot use up the ten seconds before the check.
        let added = Date.now
        world.now = { added }
        job.createdAt = added
        world.jobs.put(job)

        let processor = world.processor()
        let fresh = job
        let run = Task { await Outcome(processor.run(fresh, partPath: "")) }
        while clock.sleeperCount == 0 { await Task.yield() }
        #expect(!world.listing().contains("n"))
        await clock.advance(by: .seconds(10))
        _ = await run.value
        #expect(world.listing().contains("n"))
    }

    @Test func P7_aMissingPartIsNamedAndItsArrivalExtracts() async throws {
        let world = try ArchiveWorld()
        let (content, parts) = try await sevenZipSet(world)
        let processor = world.processor()
        let jobs = world.set([parts[0].lastPathComponent, parts[2].lastPathComponent])
        try await world.finish(jobs[0], from: parts[0], on: processor)
        let third = try await world.finish(jobs[1], from: parts[2], on: processor)
        #expect(third.warnings == ["“set.7z.001” is incomplete: missing part 2."])
        #expect(third.job != nil)
        #expect(world.listing() == ["set.7z.001", "set.7z.003"])

        var second = world.job(parts[1].lastPathComponent)
        second.archiveSetID = jobs[0].archiveSetID
        try await world.finish(second, from: parts[1], on: processor)
        #expect(world.read("set/movie.bin") == content)
    }

    @Test func P7_aPartMissingAtTheEndIsFoundByTheTool() async throws {
        let world = try ArchiveWorld()
        let volumes = Rar5.volumes("inner.bin", world.data(3_000), count: 3)
        let processor = world.processor()
        let jobs = world.set(["m.part1.rar", "m.part2.rar"])
        try await world.finish(jobs[0], from: try world.write("m.part1.rar", volumes[0]), on: processor)
        let outcome = try await world.finish(jobs[1], from: try world.write("m.part2.rar", volumes[1]), on: processor)
        #expect(outcome.warnings == ["“m.part1.rar” is incomplete: missing part 3."])
        #expect(world.listing() == ["m.part1.rar", "m.part2.rar"])
    }

    @Test(arguments: [("h.7z", ["-mhe=on"]), ("d.7z", []), ("z.zip", [])])
    func P8_wrongThenRightPassword(_ name: String, options: [String]) async throws {
        var world = try ArchiveWorld()
        // 7-Zip behind a guard that fails if the password ever shows up among the arguments.
        let guarded = try world.write("guard.sh", Data("""
        #!/bin/sh
        case "$*" in *"s3kr1t"*) echo "password in arguments"; exit 9;; esac
        exec \(sevenZipPath) "$@"
        """.utf8))
        chmod(guarded.path(percentEncoded: false), 0o755)
        world.tools.paths[.sevenZip] = guarded.path(percentEncoded: false)
        // 7-Zip will not put a password outside ASCII on a zip.
        let password = name.hasSuffix("zip") ? "s3kr1t pass word" : "s3kr1t pässword"
        world.prompt = PasswordPrompt(["nope", password], remember: true)
        try world.write("secret.txt", Data("contents".utf8))
        try await world.sevenZip(["a", "-p\(password)"] + options + [name, "secret.txt"])
        let job = try world.place(world.work.appending(path: name))

        let outcome = await Outcome(world.processor().run(job, partPath: ""))

        #expect(outcome.warnings.isEmpty)
        let base = String(name.prefix(1))
        #expect(world.read("\(base)/secret.txt") == Data("contents".utf8))
        #expect(await world.prompt.asked == [false, true])
        let key = ExtractStage.setID(job, try #require(ArchiveSource.locate(world.downloads.appending(path: name))))
        #expect(try world.secrets.get(.archivePassword(setID: key)) == password)
        #expect(!outcome.warnings.joined().contains("s3kr1t"))
    }

    @Test func P8_aStoredPasswordIsUsedWithoutAsking() async throws {
        var world = try ArchiveWorld()
        try world.write("secret.txt", Data("contents".utf8))
        try await world.sevenZip(["a", "-pkept", "-mhe=on", "k.7z", "secret.txt"])
        let job = try world.place(world.work.appending(path: "k.7z"))
        let key = ExtractStage.setID(job, try #require(ArchiveSource.locate(world.downloads.appending(path: "k.7z"))))
        try world.secrets.set("kept", for: .archivePassword(setID: key))
        world.prompt = PasswordPrompt()
        _ = await Outcome(world.processor().run(job, partPath: ""))
        #expect(world.read("k/secret.txt") != nil)
        #expect(await world.prompt.asked.isEmpty)
    }

    @Test func P8_cancellingThePromptLeavesTheArchive() async throws {
        let world = try ArchiveWorld()
        try world.write("secret.txt", Data("contents".utf8))
        try await world.sevenZip(["a", "-pkept", "c.7z", "secret.txt"])
        let job = try world.place(world.work.appending(path: "c.7z"))
        let outcome = await Outcome(world.processor().run(job, partPath: ""))
        #expect(outcome.warnings == ["“c.7z” needs a password and was not extracted."])
        #expect(world.listing() == ["c.7z"])
    }

    @Test func aDamagedArchiveIsReportedAndKept() async throws {
        var world = try ArchiveWorld()
        world.settings.afterExtract = .trash
        let parts = try await sevenZipSet(world).parts
        var bytes = try Data(contentsOf: parts[1])
        bytes.replaceSubrange(1_000..<5_000, with: Data(count: 4_000))
        try bytes.write(to: parts[1])
        let processor = world.processor()
        let jobs = world.set(parts.map(\.lastPathComponent))
        var last: Outcome?
        for (job, part) in zip(jobs, parts) { last = try await world.finish(job, from: part, on: processor) }
        #expect(last?.warnings == ["“set.7z.001” is damaged and was not extracted."])
        #expect(world.listing() == ["set.7z.001", "set.7z.002", "set.7z.003"])
        #expect(world.trash.contents.isEmpty)
    }

    // MARK: Hostile archives

    private func expectRefused(_ world: ArchiveWorld, _ job: Job, sourceLocation: SourceLocation = #_sourceLocation) async {
        let before = world.everything()
        let outcome = await Outcome(world.processor().run(job, partPath: ""))
        #expect(outcome.warnings.count == 1, sourceLocation: sourceLocation)
        #expect(outcome.warnings.first?.hasPrefix("Archive tried to write outside its folder") == true,
                "\(outcome.warnings)", sourceLocation: sourceLocation)
        #expect(outcome.job != nil, sourceLocation: sourceLocation)
        #expect(world.everything() == before, sourceLocation: sourceLocation)
    }

    @Test(arguments: ["../evil.txt", "a/../../evil.txt", "/tmp/macdm-test-must-not-exist/evil.txt", "..\\evil.txt"])
    func P9_entryNamesThatLeaveTheFolder(_ path: String) async throws {
        let world = try ArchiveWorld()
        let archive = try await world.hostileZip("bad.zip", files: ["fine.txt", path])
        await expectRefused(world, try world.place(archive))
        #expect(!FileManager.default.fileExists(atPath: "/tmp/macdm-test-must-not-exist"))
    }

    @Test(arguments: [
        [["out", "../../work"]], [["abs", "/etc"]], [["a", "."], ["b", "a/.."]], [["d/up", "../../x"]],
    ])
    func P9_linksThatLeaveTheFolder(_ links: [[String]]) async throws {
        let world = try ArchiveWorld()
        let archive = try await world.hostileZip("bad.zip", files: ["fine.txt"], links: links.map { ($0[0], $0[1]) })
        await expectRefused(world, try world.place(archive))
    }

    @Test(arguments: [["way", "Way/file"], ["caf\u{e9}", "cafe\u{301}/file"]])
    func P9_writingThroughALinkIsRefused(_ paths: [String]) async throws {
        let world = try ArchiveWorld()
        let archive = try await world.hostileZip("bad.zip", files: [paths[1]], links: [(paths[0], "sub")])
        await expectRefused(world, try world.place(archive))
    }

    @Test(arguments: ["t.tar", "s.7z"])
    func P9_linksInTarAndSevenZip(_ name: String) async throws {
        let world = try ArchiveWorld()
        try world.write("src/fine.txt", Data("x".utf8))
        try FileManager.default.createSymbolicLink(
            atPath: world.work.appending(path: "src/out").path(percentEncoded: false), withDestinationPath: "../../..")
        if name.hasSuffix("tar") {
            try await world.tool("/usr/bin/bsdtar", ["-cf", name, "-C", "src", "."])
        } else {
            try await world.sevenZip(["a", "-snl", name, "./src/*"])
        }
        await expectRefused(world, try world.place(world.work.appending(path: name)))
    }

    @Test func P9_linkInARar() async throws {
        let world = try ArchiveWorld()
        let file = try world.write("l.rar", Rar5.volumes("evil", Data(), count: 1, link: "../../work")[0])
        await expectRefused(world, try world.place(file))
    }

    @Test func P9_linkInAMacZipGivenToDitto() async throws {
        let world = try ArchiveWorld()
        let archive = try await world.hostileZip("bad.zip", files: ["__MACOSX/._x", "x"], links: [("out", "/etc")])
        #expect(ZipPeek(archive).hasMacMetadata)
        await expectRefused(world, try world.place(archive))
    }

    @Test func P9_aToolThatTriesToWriteOutsideCannot() async throws {
        var world = try ArchiveWorld()
        let outside = world.temporary.url.appending(path: "escaped").path(percentEncoded: false)
        // Lists an innocent archive, then writes wherever it likes.
        let rogue = try world.write("rogue.sh", Data("""
        #!/bin/sh
        case "$1" in
        i) printf 'Codecs:\\n  D 40303 Rar3\\n  D 40305 Rar5\\n';;
        l) printf -- '----------\\nPath = fine\\nSize = 1\\n';;
        t) exit 0;;
        x) echo x > '\(outside)'; echo x > ../../escaped2; for a in "$@"; do case "$a" in -o*) echo ok > "${a#-o}/fine";; esac; done;;
        esac
        exit 0
        """.utf8))
        chmod(rogue.path(percentEncoded: false), 0o755)
        world.tools.paths[.sevenZip] = rogue.path(percentEncoded: false)
        try Data("x".utf8).write(to: world.downloads.appending(path: "r.rar"))
        _ = await Outcome(world.processor().run(world.job("r.rar"), partPath: ""))
        #expect(world.read("r/fine") == Data("ok\n".utf8))
        #expect(!FileManager.default.fileExists(atPath: outside))
        #expect(world.listing() == ["r.rar", "r"])
    }

    @Test func namesThatLookLikeSwitchesOrWildcardsAreJustNames() async throws {
        for name in ["a*.zip", "-y.zip", "@list.zip", "q?.zip"] {
            let world = try ArchiveWorld()
            try world.write("one.txt", Data("one".utf8))
            try await world.sevenZip(["a", "-tzip", "plain.zip", "one.txt"])
            try await world.sevenZip(["a", "-tzip", "other.zip", "one.txt"])
            // Decoys that a wildcard would reach.
            for decoy in ["ab.zip", "qq.zip"] {
                try FileManager.default.copyItem(at: world.work.appending(path: "other.zip"),
                                                 to: world.downloads.appending(path: decoy))
            }
            let job = try world.place(world.work.appending(path: "plain.zip"), as: name)
            let outcome = await Outcome(world.processor().run(job, partPath: ""))
            #expect(outcome.warnings.isEmpty && outcome.job?.extraction?.problem == nil && outcome.job?.extraction?.folder != nil, "\(name)")
            let folder = FileName.sanitise(String(name.dropLast(4)))
            #expect(world.listing(folder) == ["one.txt"], "\(name)")
        }
    }

    // MARK: Destination, clean-up, metadata

    @Test func nothingIsOverwrittenAndArchivesInsideStayArchives() async throws {
        let world = try ArchiveWorld()
        try world.write("readme.txt", Data("x".utf8))
        try await world.sevenZip(["a", "inner.zip", "readme.txt"])
        try await world.sevenZip(["a", "outer.zip", "inner.zip"])
        try FileManager.default.createDirectory(at: world.downloads.appending(path: "outer"), withIntermediateDirectories: true)
        try Data("mine".utf8).write(to: world.downloads.appending(path: "outer/inner.zip"))
        let job = try world.place(world.work.appending(path: "outer.zip"))

        _ = await Outcome(world.processor().run(job, partPath: ""))

        #expect(world.read("outer/inner.zip") == Data("mine".utf8))
        #expect(world.listing("outer (1)") == ["inner.zip"])
        #expect(world.listing() == ["outer.zip", "outer", "outer (1)"])
    }

    @Test func extractedFilesAreQuarantinedAndArchivesGoToTheTrashWhenAsked() async throws {
        var world = try ArchiveWorld()
        world.settings.afterExtract = .trash
        let (content, parts) = try await sevenZipSet(world)
        let processor = world.processor()
        let jobs = world.set(parts.map(\.lastPathComponent))
        let mark = Data("0083;00000000;MacDM;".utf8)
        var last: Outcome?
        for (job, part) in zip(jobs, parts) {
            try FileManager.default.copyItem(at: part, to: world.downloads.appending(path: job.name))
            #expect(Quarantine.write(mark, to: world.downloads.appending(path: job.name).path(percentEncoded: false)))
            last = try await world.finish(job, on: processor)
        }
        #expect(world.read("set/movie.bin") == content)
        #expect(Quarantine.read(world.downloads.appending(path: "set/movie.bin")) == mark)
        #expect(Quarantine.read(world.downloads.appending(path: "set")) == mark)
        #expect(world.listing() == ["set"])
        #expect(world.trash.contents.count == 3)
        #expect(last?.warnings == ["Extracted to “set”; the archive was moved to the Trash."])
        // Not a problem to show on the row.
        #expect(last?.job?.extraction?.problem == nil && last?.job?.extraction?.folder?.contains("set") == true)
    }

    @Test func aStrayVolumeThatWasNotReadStays() async throws {
        var world = try ArchiveWorld()
        world.settings.afterExtract = .trash
        let volumes = Rar5.volumes("inner.bin", world.data(100), count: 2)
        for (name, data) in [("m.part1.rar", volumes[0]), ("m.part2.rar", volumes[1]), ("m.part3.rar", Data("stray".utf8))] {
            try data.write(to: world.downloads.appending(path: name))
        }
        _ = await Outcome(world.processor().run(world.job("m.part1.rar"), partPath: ""))
        #expect(world.listing() == ["m", "m.part3.rar"])
    }

    @Test func splitZipWithZNumbers() async throws {
        let world = try ArchiveWorld()
        let content = world.data(200_000)
        try world.write("big.bin", content)
        try await world.tool("/usr/bin/zip", ["-q", "-s", "64k", "split.zip", "big.bin"])
        let names = ["split.z01", "split.z02", "split.z03", "split.zip"]
        let processor = world.processor()
        for job in world.set(names) {
            #expect(try await world.finish(job, from: world.work.appending(path: job.name), on: processor).warnings.isEmpty)
        }
        #expect(world.read("split/big.bin") == content)
    }

    @Test func macMetadataZipsGoToDitto() async throws {
        let world = try ArchiveWorld()
        try world.write("src/note.txt", Data("note".utf8))
        let note = world.work.appending(path: "src/note.txt").path(percentEncoded: false)
        #expect(setxattr(note, "com.example.tag", "v", 1, 0, 0) == 0)
        try await world.tool("/usr/bin/ditto", ["-c", "-k", "--sequesterRsrc", "src", "mac.zip"])
        _ = await Outcome(world.processor().run(try world.place(world.work.appending(path: "mac.zip")), partPath: ""))
        // ditto folds `__MACOSX` back into the files; 7-Zip would have left the folder.
        #expect(world.listing("mac") == ["note.txt"])
        #expect(getxattr(world.downloads.appending(path: "mac/note.txt").path(percentEncoded: false),
                         "com.example.tag", nil, 0, 0, 0) == 1)
    }

    /// ditto gives back the access list that the archive carries. One that forbids attributes would
    /// keep the quarantine mark off the file, and one that forbids deleting would outlive clean-up.
    @Test func anAccessListInAMacZipDoesNotKeepTheQuarantineMarkOff() async throws {
        let world = try ArchiveWorld()
        try world.write("src/run.command", Data("#!/bin/sh\n".utf8))
        let rule = "everyone deny writeextattr,writeattr,delete"
        try await world.tool("/bin/chmod", ["+a", rule, "src/run.command"])
        try await world.tool("/usr/bin/ditto", ["-c", "-k", "--sequesterRsrc", "src", "mac.zip"])
        try await world.tool("/bin/chmod", ["-N", "src/run.command"])
        let mark = Data("0083;00000000;MacDM;".utf8)
        let job = try world.place(world.work.appending(path: "mac.zip"))
        #expect(Quarantine.write(mark, to: world.downloads.appending(path: "mac.zip").path(percentEncoded: false)))

        #expect(await Outcome(world.processor().run(job, partPath: "")).warnings.isEmpty)
        let file = world.downloads.appending(path: "mac/run.command")
        #expect(FileManager.default.fileExists(atPath: file.path(percentEncoded: false)))
        #expect(Quarantine.read(file) == mark)
        try FileManager.default.removeItem(at: file)
    }

    /// ditto reads a zip from front to back and unpacks entries that its directory, which is what
    /// gets listed and measured, does not mention.
    @Test func aMacZipThatHoldsMoreThanItListsIsRefused() async throws {
        let world = try ArchiveWorld()
        let script = """
        import struct, sys, zlib
        body, directory, count = b'', b'', 0
        for name, data, listed in [(b'hidden.bin', bytes(100 << 20), False), (b'a.txt', b'hi', True), (b'__MACOSX/', b'', True)]:
            deflate = zlib.compressobj(9, zlib.DEFLATED, -15)
            packed = deflate.compress(data) + deflate.flush()
            fields = (20, 0, 8, 0, 0x5a21, zlib.crc32(data), len(packed), len(data), len(name), 0)
            if listed:
                count += 1
                directory += struct.pack('<IHHHHHHIIIHHHHHII', 0x02014b50, 0x314, *fields, 0, 0, 0, 0o100644 << 16, len(body)) + name
            body += struct.pack('<IHHHHHIIIHH', 0x04034b50, *fields) + name + packed
        end = struct.pack('<IHHHHIIH', 0x06054b50, 0, 0, count, count, len(directory), len(body), 0)
        open(sys.argv[1], 'wb').write(body + directory + end)
        """
        let archive = world.work.appending(path: "bomb.zip")
        try await world.tool("/usr/bin/python3", ["-I", "-c", script, archive.path(percentEncoded: false)])
        let outcome = await Outcome(world.processor().run(try world.place(archive), partPath: ""))
        #expect(outcome.warnings == ["“bomb.zip” was not extracted. It holds more than it says. What was unpacked is in “bomb (incomplete)”; MacDM removes nothing."])
        #expect(world.listing() == ["bomb.zip", "bomb (incomplete)"])
    }

    @Test(arguments: ["p.tar.gz", "p.tar.xz"])
    func compressedTarIsUnpackedAllTheWay(_ name: String) async throws {
        let world = try ArchiveWorld()
        try world.write("src/a.txt", Data("a".utf8))
        try await world.tool("/usr/bin/bsdtar", ["-c", name.hasSuffix("gz") ? "-z" : "-J", "-f", name, "-C", "src", "."])
        _ = await Outcome(world.processor().run(try world.place(world.work.appending(path: name)), partPath: ""))
        #expect(world.listing("p") == ["a.txt"])
    }

    @Test func P10_withoutSevenZipRarStaysAndZipStillExtracts() async throws {
        var world = try ArchiveWorld()
        world.tools = FixedTools()
        try Data("x".utf8).write(to: world.downloads.appending(path: "r.rar"))
        let processor = world.processor()
        var failures = processor.extractionFailures().makeAsyncIterator()
        let rar = await Outcome(processor.run(world.job("r.rar"), partPath: ""))
        // Also on the job, and told to whoever listens: a warning alone is easily missed.
        #expect(rar.job?.extraction == ExtractionResult(problem: rar.warnings.first))
        let failure = await failures.next()
        #expect(failure?.archiveName == "r.rar" && failure?.message == rar.warnings.first && failure?.jobID == rar.job?.id)
        #expect(rar.warnings == ["MacDM’s own 7-Zip is missing, so “r.rar” was not extracted. Install MacDM again to get it back."])
        #expect(rar.job != nil)

        try world.write("one.txt", Data("one".utf8))
        try await world.tool("/usr/bin/zip", ["-q", "z.zip", "one.txt"])
        try await world.sevenZip(["a", "s.7z", "one.txt"])
        for name in ["z.zip", "s.7z"] {
            let outcome = await Outcome(world.processor().run(
                try world.place(world.work.appending(path: name)), partPath: ""))
            #expect(outcome.warnings.isEmpty, "\(name)")
            #expect(world.listing(String(name.prefix(1))) == ["one.txt"])
        }
        try await world.tool("/usr/bin/zip", ["-q", "-P", "pw", "e.zip", "one.txt"])
        let locked = await Outcome(world.processor().run(
            try world.place(world.work.appending(path: "e.zip")), partPath: ""))
        #expect(locked.warnings == ["MacDM’s own 7-Zip is missing, so “e.zip” was not extracted. Install MacDM again to get it back."])
    }

    @Test func tooLittleSpaceStopsBeforeAnythingIsWritten() async throws {
        var world = try ArchiveWorld()
        world.space = 1_000
        try world.write("big.bin", Data(count: 100_000))
        try await world.sevenZip(["a", "bomb.7z", "big.bin"])
        let outcome = await Outcome(world.processor().run(
            try world.place(world.work.appending(path: "bomb.7z")), partPath: ""))
        #expect(outcome.warnings.first?.hasPrefix("“bomb.7z” was not extracted.") == true)
        #expect(world.listing() == ["bomb.7z"])
    }

    /// An unar without its lsar beside it lists nothing, so only the free space can be the limit.
    @Test func withoutAListingTheFreeSpaceIsTheLimit() async throws {
        var world = try ArchiveWorld()
        world.tools = FixedTools()
        // Writes 200 MB, then goes on for a while.
        let unar = try world.write("tools/unar", Data("""
        #!/bin/bash
        n=0
        while [ $SECONDS -lt 1200 ]; do
          if [ $n -lt 200 ]; then printf '%01000000d' 0; n=$((n + 1)); else sleep 1; fi
        done > big
        """.utf8))
        chmod(unar.path(percentEncoded: false), 0o755)
        world.tools.paths[.unar] = unar.path(percentEncoded: false)
        world.space = 100_000_000
        try Data("x".utf8).write(to: world.downloads.appending(path: "r.rar"))
        let started = ContinuousClock.now
        let outcome = await Outcome(world.processor().run(world.job("r.rar"), partPath: ""))
        // Far less than the tool would take, and enough for a busy Mac.
        #expect(ContinuousClock.now - started < .seconds(600))
        #expect(outcome.warnings.count == 1 && outcome.warnings.first?.contains("Not enough space") == true, "\(outcome.warnings)")
        // What it wrote until then is the owner's to remove.
        #expect(world.listing() == ["r.rar", "r (incomplete)"])
        #expect(outcome.warnings.first?.contains("“r (incomplete)”") == true)

        // Nor is it started when not even the archive itself would fit again.
        world.space = 0
        let full = await Outcome(world.processor().run(world.job("r.rar"), partPath: ""))
        #expect(full.warnings.first?.contains("Not enough space") == true)
    }

    /// A fake 7-Zip that lists one file and, asked to unpack, runs `unpack` in the folder for the content.
    private func fakeSevenZip(_ world: inout ArchiveWorld, unpack: String) throws {
        let script = try world.write("fake-\(UUID().uuidString).sh", Data("""
        #!/bin/sh
        case "$1" in
        i) printf 'Codecs:\\n  D 40303 Rar3\\n  D 40305 Rar5\\n';;
        l) printf -- '----------\\nPath = fine\\nSize = 1\\n';;
        x) \(unpack);;
        esac
        exit 0
        """.utf8))
        chmod(script.path(percentEncoded: false), 0o755)
        world.tools.paths[.sevenZip] = script.path(percentEncoded: false)
    }

    private func archive(_ world: ArchiveWorld, _ name: String = "s.rar") throws -> Job {
        try Data("x".utf8).write(to: world.downloads.appending(path: name))
        var job = world.job(name)
        job.status = .completed
        return job
    }

    /// Only the owner discards. A pipeline that is cancelled, as when MacDM quits, keeps what there is.
    @Test func cancellingStopsTheToolAndKeepsWhatItMade() async throws {
        var world = try ArchiveWorld()
        try fakeSevenZip(&world, unpack: "echo part > partial; echo ' 1% T partial'; while :; do :; done")
        try Data("x".utf8).write(to: world.downloads.appending(path: "s.rar"))
        let job = world.job("s.rar")
        let processor = world.processor()
        var events: [PostEvent] = []
        for await event in processor.run(job, partPath: "") {
            events.append(event)
            if case .fraction = event { await processor.cancel(job.id) }
        }
        // Only the extract stage runs here; after a finalise stage this ends `.done` with a warning.
        #expect(Outcome.code(events.last) == "cancelled")
        #expect(world.listing() == ["s.rar", "s (incomplete)"])
        #expect(world.listing("s (incomplete)") == ["partial"])
    }

    /// "Stop", which the owner agreed to: the tool ends and what it made goes.
    @Test func stopThatTheOwnerAgreedToRemovesWhatWasUnpacked() async throws {
        var world = try ArchiveWorld()
        try fakeSevenZip(&world, unpack: "echo part > partial; echo ' 1% T partial'; while :; do :; done")
        let job = try archive(world)
        let processor = world.processor()
        var events: [PostEvent] = []
        for await event in processor.extract(job) {
            events.append(event)
            if case .fraction = event { await processor.stopExtracting(job.id) }
        }
        #expect(Outcome.code(events.last) == "cancelled")
        #expect(world.listing() == ["s.rar"])

        // The agreement was for that once: stopped any other way the next time, it is kept.
        for await event in processor.extract(job) {
            if case .fraction = event { await processor.cancel(job.id) }
        }
        #expect(world.listing() == ["s.rar", "s (incomplete)"])
    }

    /// The Finder leaves a file in every folder it is shown. Looking at the extraction is no attack.
    @Test func whatTheFinderLeavesBesideTheContentIsNoObjection() async throws {
        var world = try ArchiveWorld()
        try fakeSevenZip(&world, unpack: "printf x > fine; printf finder > ../.DS_Store")
        let outcome = await Outcome(world.processor().extract(try archive(world)))
        #expect(outcome.job?.extraction?.folder?.hasSuffix("/downloads/s/") == true && outcome.job?.extraction?.problem == nil)
        #expect(outcome.job?.warnings.isEmpty == true)
        #expect(world.listing() == ["s.rar", "s"])
        #expect(world.listing("s") == ["fine"])
    }

    /// Anything else beside the content is not ours to remove either: it stays, and is named.
    @Test func whatElseIsBesideTheContentIsLeftAndNamed() async throws {
        var world = try ArchiveWorld()
        try fakeSevenZip(&world, unpack: "printf x > fine; printf y > ../stray")
        let outcome = await Outcome(world.processor().extract(try archive(world)))
        #expect(outcome.job?.warnings == ["It also made “stray” beside its own folder, which was left in “s.macdm-extracting”."])
        #expect(outcome.job?.extraction?.folder?.hasSuffix("/downloads/s/") == true)
        #expect(world.listing() == ["s.rar", "s", "s.macdm-extracting"])
        #expect(world.listing("s.macdm-extracting") == ["stray"])
        #expect(world.listing("s") == ["fine"])
    }

    @Test func extractOnRequestRunsWithAutoExtractOff() async throws {
        var world = try ArchiveWorld()
        world.settings.autoExtract = false
        try world.write("one.txt", Data("one".utf8))
        try await world.sevenZip(["a", "m.7z", "one.txt"])
        var job = try world.place(world.work.appending(path: "m.7z"))
        job.status = .completed
        let processor = world.processor()
        #expect(await Outcome(processor.run(job, partPath: "")).stages.isEmpty)

        let manual = await Outcome(processor.extract(job))
        #expect(manual.job != nil)
        #expect(world.listing("m") == ["one.txt"])
        // Asked again, it extracts again, beside the first.
        _ = await Outcome(processor.extract(job))
        #expect(world.listing("m (1)") == ["one.txt"])

        try Data("junk".utf8).write(to: world.downloads.appending(path: "j.7z"))
        #expect(await Outcome(processor.extract(world.job("j.7z"))).error?.code == "extractionFailed")
    }

    /// Checking is measured by itself; the unpacking then begins at nothing, with what it writes.
    @Test func checkingAndUnpackingAreMeasuredApart() async throws {
        var world = try ArchiveWorld()
        let fake = try world.write("steps.sh", Data("""
        #!/bin/sh
        case "$1" in
        i) printf 'Codecs:\\n  D 40303 Rar3\\n  D 40305 Rar5\\n';;
        l) printf -- '----------\\nPath = fine\\nSize = 1\\n';;
        t) echo ' 99%'; echo ' 30% T fine'; echo '100% 1';;
        x) echo ' 99%'; echo ' 50% - fine'; printf x > fine; echo '100% 1';;
        esac
        exit 0
        """.utf8))
        chmod(fake.path(percentEncoded: false), 0o755)
        world.tools.paths[.sevenZip] = fake.path(percentEncoded: false)
        try Data("x".utf8).write(to: world.downloads.appending(path: "s.rar"))
        var job = world.job("s.rar")
        job.status = .completed
        let outcome = await Outcome(world.processor().extract(job))
        let shown = outcome.events.filter { if case .done = $0 { false } else { true } }
        #expect(shown == [
            .stage(.checkingArchive), .stage(.checkingArchive), .fraction(0.3), .fraction(1),
            .stage(.extracting), .size(1), .fraction(0.5), .fraction(1),
        ])
        #expect(world.listing("s") == ["fine"])
    }

    /// "Extract To…": the folder is made where the owner said, and nothing beside the archive.
    @Test func extractingIntoAChosenFolder() async throws {
        var world = try ArchiveWorld()
        world.settings.autoExtract = false
        try world.write("one.txt", Data("one".utf8))
        try await world.sevenZip(["a", "m.7z", "one.txt"])
        var job = try world.place(world.work.appending(path: "m.7z"))
        job.status = .completed
        let elsewhere = world.temporary.url.appending(path: "other disk", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: elsewhere, withIntermediateDirectories: true)

        let outcome = await Outcome(world.processor().extract(job, into: elsewhere))

        #expect(outcome.job?.extraction?.folder?.hasSuffix("/other disk/m/") == true)
        #expect(try FileManager.default.contentsOfDirectory(atPath: elsewhere.path(percentEncoded: false)) == ["m"])
        #expect(try String(contentsOf: elsewhere.appending(path: "m/one.txt"), encoding: .utf8) == "one")
        #expect(world.listing() == ["m.7z"])
    }

    @Test func anExtractionIsAnnouncedToTheWebhook() async throws {
        var world = try ArchiveWorld()
        let hook = try LoopbackHook()
        defer { hook.stop() }
        world.settings.webhook = Webhook(enabled: true, hasURL: true)
        try world.secrets.set(hook.address, for: .webhookURL)
        try world.write("one.txt", Data("one".utf8))
        try await world.sevenZip(["a", "w.7z", "one.txt"])
        _ = await Outcome(world.processor().run(try world.place(world.work.appending(path: "w.7z")), partPath: ""))
        let request = try #require(hook.requests.first)
        #expect(request.json["event"] as? String == "archive.extracted")
        let info = try #require(request.json["job"] as? [String: Any])
        #expect(info["name"] as? String == "w.7z")
        #expect((info["path"] as? String)?.hasSuffix("/downloads/w") == true)
    }

    @Test func anAdoptedDownloadIsTestedEvenWithAutoExtractOff() async throws {
        var world = try ArchiveWorld()
        world.settings.autoExtract = false
        try world.write("one.txt", Data("one".utf8))
        try await world.sevenZip(["a", "ok.7z", "one.txt"])
        var good = try world.place(world.work.appending(path: "ok.7z"))
        good.origin = .hyperDM(adopted: true)
        #expect(await Outcome(world.processor().run(good, partPath: "")).job?.verification == .passed)
        try Data("junk".utf8).write(to: world.downloads.appending(path: "bad.7z"))
        var bad = world.job("bad.7z")
        bad.origin = .hyperDM(adopted: true)
        #expect(await Outcome(world.processor().run(bad, partPath: "")).job?.verification == .failed(actual: ""))
        #expect(world.listing() == ["ok.7z", "bad.7z"])
    }
}

@Suite struct SevenZipProgressTests {
    private func fractions(_ chunks: [String]) -> [Double] {
        let seen = Mutex<[Double]>([])
        let read = Extractor.percentages { value in seen.withLock { $0.append(value) } }
        for chunk in chunks { read(Data(chunk.utf8)) }
        return seen.withLock { $0 }
    }

    /// Opening a large set counts to the end in seconds, and leaves a bare "99%" behind when the
    /// work begins. Taken for the work itself, the bar would stand at the end for the half hour
    /// that the work takes.
    @Test func thePercentagesOfOpeningTheArchiveAreNotTheWork() {
        let erase = String(repeating: "\u{8}", count: 12)
        let output = [
            "\nTesting archive: /d/set.part01.rar\n",
            " 11% 1 Open", erase + " 55% 5 Open", erase + " 99% 9 Open", erase,
            "--\nPath = /d/set.part01.rar\nType = Rar5\nVolumes = 9\n\n",
            // The total is that of the work already; what is done is still the opening's.
            " 99%", erase,
            "  0% T Open Me.txt", erase + "  3% 1 T data/a.bin", erase + "  3% 2", erase + " 47% 12 T data/b.bin", erase + "100% 295",
        ]
        #expect(fractions(output) == [0, 0.03, 0.47, 1])
    }

    /// Without anything to open first, the bare lines before the first file say nothing either.
    @Test func theWorkBeginsWithItsFirstFile() {
        #expect(fractions(["  0%", "\r  7%\r", "  7% T a", "\r 50% T a\r", "\n100% 1\n", "101% 1", "no 5% T a"]) == [0.07, 0.5, 1])
    }

    /// Should a line fall behind the last, the count follows it: a bar that stands at the end while
    /// the work goes on says nothing.
    @Test func aLineThatFallsBehindIsFollowed() {
        #expect(fractions([" 90% 3 T a", " 2% T b", " 3% T b"]) == [0.9, 0.02, 0.03])
    }
}

@Suite struct ExtractedTreeTests {
    @Test func whatReachesOutsideIsCaught() throws {
        let temporary = try TemporaryDirectory()
        let outside = temporary.url.appending(path: "outside")
        try Data("mine".utf8).write(to: outside)
        func tree(_ make: (String) throws -> Void) throws -> Bool {
            let root = temporary.url.appending(path: UUID().uuidString, directoryHint: .isDirectory)
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
            try make(root.path(percentEncoded: false))
            return ExtractedTree.secure(root, quarantine: nil)
        }
        let files = FileManager.default
        #expect(try tree { try files.createSymbolicLink(atPath: $0 + "l", withDestinationPath: "../outside") } == false)
        #expect(try tree { try files.createSymbolicLink(atPath: $0 + "l", withDestinationPath: "/etc") } == false)
        #expect(try tree { try files.createSymbolicLink(atPath: $0 + "l", withDestinationPath: "../../gone") } == false)
        #expect(try tree { try files.linkItem(atPath: outside.path(percentEncoded: false), toPath: $0 + "hard") } == false)
        #expect(try tree {
            try Data().write(to: URL(filePath: $0 + "a"))
            try files.linkItem(atPath: $0 + "a", toPath: $0 + "b")
            try files.createSymbolicLink(atPath: $0 + "l", withDestinationPath: "a")
            try files.createSymbolicLink(atPath: $0 + "dangling", withDestinationPath: "later")
        })
        #expect(try String(contentsOf: outside, encoding: .utf8) == "mine")
    }

    /// A link that points outside is taken away and said; the files beside it stay. An hour of
    /// unpacking is not thrown away for it.
    @Test func aLinkThatPointsOutsideIsRemovedAndTheRestIsKept() throws {
        let temporary = try TemporaryDirectory()
        let outside = temporary.url.appending(path: "outside")
        try Data("mine".utf8).write(to: outside)
        let root = temporary.url.appending(path: "r", directoryHint: .isDirectory)
        let files = FileManager.default
        try files.createDirectory(at: root.appending(path: "d"), withIntermediateDirectories: true)
        let path = root.path(percentEncoded: false)
        try Data("x".utf8).write(to: root.appending(path: "fine"))
        try files.createSymbolicLink(atPath: path + "out", withDestinationPath: "/etc")
        try files.createSymbolicLink(atPath: path + "d/up", withDestinationPath: "../../outside")
        try files.createSymbolicLink(atPath: path + "in", withDestinationPath: "fine")
        try files.linkItem(atPath: outside.path(percentEncoded: false), toPath: path + "hard")

        let findings = ExtractedTree.examine(root, quarantine: nil)

        #expect(findings.removedLinks.sorted() == ["d/up", "out"])
        #expect(findings.shared == ["hard"])
        #expect(findings.unmarked.isEmpty && findings.unreadable.isEmpty && !findings.isClean)
        #expect(Set(try files.contentsOfDirectory(atPath: path)) == ["fine", "d", "in", "hard"])
        #expect(try files.contentsOfDirectory(atPath: path + "d").isEmpty)
        #expect(try String(contentsOf: outside, encoding: .utf8) == "mine")
        #expect(findings.warnings.count == 2)
        #expect(findings.warnings.first?.hasPrefix("Links that pointed outside the folder were removed: 2. The first was “") == true)
        #expect(findings.warnings.last == "“hard” is also linked from outside the extracted folder.")
        // Nothing to say about a tree that is in order.
        #expect(ExtractedTree.examine(root.appending(path: "d", directoryHint: .isDirectory), quarantine: nil).warnings.isEmpty)
    }

    @Test func specialFilesAndSetIDBitsAreRemoved() throws {
        let temporary = try TemporaryDirectory()
        let root = temporary.url.appending(path: "r", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let tool = root.appending(path: "tool").path(percentEncoded: false)
        try Data().write(to: URL(filePath: tool))
        chmod(tool, 0o6755)
        #expect(mkfifo(root.appending(path: "pipe").path(percentEncoded: false), 0o600) == 0)
        #expect(ExtractedTree.secure(root, quarantine: nil))
        var info = stat()
        #expect(lstat(tool, &info) == 0 && info.st_mode & 0o7777 == 0o755)
        #expect(!FileManager.default.fileExists(atPath: root.appending(path: "pipe").path(percentEncoded: false)))
    }

    @Test func listingsThatCannotBeReadWithCertaintyAreRefused() {
        #expect(ArchiveListing.parseTar("lrwxr-xr-x  0 1 1  0 Dec 27 10:56 a -> b -> c\n") == nil)
        #expect(ArchiveListing.parseTar("garbage\n") == nil)
        #expect(ArchiveListing.parseTar("-rw-r--r--  0 501 20 3 Jan  1  1970 a b\n")?.first?.path == "a b")
        #expect(ArchiveListing.isHostile([ArchiveEntry(path: "h", hardLinkTarget: "/etc/hosts")]))
        #expect(ArchiveListing.isHostile([ArchiveEntry(path: "l", isSymbolicLink: true)]))
        #expect(!ArchiveListing.isHostile([
            ArchiveEntry(path: "./App.app/Contents/A", isSymbolicLink: true, linkTarget: "../B"),
            ArchiveEntry(path: "x..y/z"),
        ]))
    }
}
