import Foundation
import MacDMModels
import Testing
@testable import MacDMPost

@Suite struct SortTests {
    @Test(arguments: [
        ("a.mp4", "Video"), ("a.mp3", "Music"), ("a.pdf", "Documents"), ("a.zip", "Archives"),
        ("a.dmg", "Apps"), ("a.png", "Images"), ("a.xyz", "Other"),
    ])
    func P3_fileLandsInItsCategoryFolder(_ name: String, _ folder: String) async throws {
        var world = try World()
        world.settings.sortIntoCategoryFolders = true
        let job = world.job(name)
        let outcome = await world.run(job, partPath: try world.part(for: job))

        #expect(world.listing() == [folder])
        #expect(world.listing(folder) == [name])
        #expect(outcome.job?.finalPath
            == world.downloads.appending(path: "\(folder)/\(name)").path(percentEncoded: false))
        #expect(outcome.job?.destinationDirectory == job.destinationDirectory)
        #expect(outcome.stages == [.sorting, .finalising])
    }

    @Test func P3_explicitDestinationIsNotSorted() async throws {
        var world = try World()
        world.settings.sortIntoCategoryFolders = true
        let chosen = world.temporary.url.appending(path: "chosen", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: chosen, withIntermediateDirectories: true)
        let job = world.job("a.mp4", in: chosen)
        let outcome = await world.run(job, partPath: try world.part(for: job))

        #expect(outcome.job?.finalPath == chosen.appending(path: "a.mp4").path(percentEncoded: false))
        #expect(world.listing().isEmpty)
    }

    @Test func P3_anotherSpellingOfTheDownloadFolderIsStillSorted() async throws {
        var world = try World()
        world.settings.sortIntoCategoryFolders = true
        let link = world.temporary.url.appending(path: "link")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: world.downloads)
        world.settings.downloadDirectory = link.path(percentEncoded: false)
        let job = world.job("a.mp4")
        _ = await world.run(job, partPath: try world.part(for: job))
        #expect(world.listing("Video") == ["a.mp4"])
    }

    @Test func P3_offLeavesTheFileWhereItIs() async throws {
        let world = try World()
        let job = world.job("a.mp4")
        let outcome = await world.run(job, partPath: try world.part(for: job))
        #expect(world.listing() == ["a.mp4"])
        #expect(outcome.stages == [.finalising])
    }

    @Test func P3_duplicatesAreJudgedInTheCategoryFolder() async throws {
        var world = try World()
        world.settings.sortIntoCategoryFolders = true
        try world.write("a.mp4")
        let video = world.downloads.appending(path: "Video", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: video, withIntermediateDirectories: true)
        try world.write("a.mp4", in: video)
        let job = world.job("a.mp4")
        _ = await world.run(job, partPath: try world.part(for: job))

        #expect(world.listing("Video") == ["a.mp4", "a (1).mp4"])
        #expect(world.read("a.mp4") == "old")
    }

    @Test func P3_categoryFolderBlockedByAFileFails() async throws {
        var world = try World()
        world.settings.sortIntoCategoryFolders = true
        try world.write("Video")
        let job = world.job("a.mp4")
        let outcome = await world.run(job, partPath: try world.part(for: job))

        #expect(outcome.error?.code == "sortFailed")
        #expect(world.read("a.mp4.macdmpart") == "new")
        #expect(world.read("Video") == "old")
    }

    @Test func P3_setMembersShareTheArchivesFolder() async throws {
        var world = try World()
        world.settings.sortIntoCategoryFolders = true
        var job = world.job("x.part02.rar", setID: "set")
        job.category = .other
        _ = await world.run(job, partPath: try world.part(for: job))
        #expect(world.listing("Archives") == ["x.part02.rar"])
    }

    /// Sorting changed between two parts: the later one goes where the earlier one is.
    @Test(arguments: [true, false])
    func P3_setMemberFollowsAnEarlierOne(_ sortingNow: Bool) async throws {
        var world = try World()
        world.settings.sortIntoCategoryFolders = sortingNow
        let folder = sortingNow ? world.downloads
            : world.downloads.appending(path: "Archives", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try world.write("x.part01.rar", in: folder)
        var first = world.job("x.part01.rar", setID: "set")
        first.finalPath = folder.appending(path: "x.part01.rar").path(percentEncoded: false)
        world.others = [first]

        let job = world.job("x.part02.rar", setID: "set")
        let outcome = await world.run(job, partPath: try world.part(for: job))
        #expect(outcome.job?.finalPath == folder.appending(path: "x.part02.rar").path(percentEncoded: false))
    }
}
