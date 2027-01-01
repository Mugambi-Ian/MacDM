import Foundation
import MacDMModels
import SwiftUI
import Testing
@testable import MacDM

/// In the tree, folders can be made and renamed, and downloads renamed and put into folders.
@MainActor
struct FolderActionTests {
    private let fixture = DesktopFixture()
    private var model: AppModel { fixture.model }
    private var queue: SpyQueue { fixture.queue }
    private let home = "/nonexistent/macdm-tests"

    private func eventually(_ condition: () async -> Bool, sourceLocation: SourceLocation = #_sourceLocation) async {
        for _ in 0..<500 {
            if await condition() { return }
            try? await Task.sleep(for: .milliseconds(10))
        }
        Issue.record("Condition not met in time", sourceLocation: sourceLocation)
    }

    @discardableResult
    private func show(_ name: String, _ status: JobStatus = .completed, in folder: String? = nil) async -> Job {
        var job = fixture.job(name, status)
        if let folder {
            job.destinationDirectory = folder
            if status == .completed { job.finalPath = folder + "/" + name }
        }
        model.handle(.jobChanged(job))
        model.rebuild()
        await queue.hold(model.boxes.values.map(\.row.job))
        return job
    }

    private func titles(_ folders: [FolderBox]) -> [String] { folders.flatMap { [$0.title] + titles($0.folders) } }

    @Test func aNewFolderIsMadeOnDiskAndShownEmpty() async {
        model.listStyle = .tree
        await show("a.zip")
        let top = try! #require(model.tree.first)
        // File > New Folder… knows where: the only folder, then the selected one.
        #expect(model.folderForNewFolder == home)
        model.listStyle = .list
        #expect(model.folderForNewFolder == nil)
        model.listStyle = .tree
        model.askForNewFolder(in: top.path)
        #expect(model.prompt?.kind == .newFolder && model.prompt?.folder == home)

        await model.makeFolder(in: home, named: "PS5")
        #expect(await queue.fileCommands == ["new \(home) PS5"])
        #expect(model.madeFolders == [home + "/PS5"])
        let made = try! #require(model.tree.first?.folders.first)
        #expect(made.path == home + "/PS5" && made.all.isEmpty && made.countText == "No downloads")
        #expect(model.tableSelection == [made.id] && model.selection.isEmpty)
        #expect(model.alert == nil)

        // One that is gone from the disk is no row any more.
        fixture.system.gone = [home + "/PS5"]
        await model.checkFiles()
        #expect(model.madeFolders.isEmpty && model.tree.first?.folders.isEmpty == true)
    }

    @Test func aFolderThatCannotBeMadeIsSaid() async {
        model.listStyle = .tree
        await show("a.zip")
        await queue.refuseFiles(with: .nameTaken("PS5"))
        await model.makeFolder(in: home, named: "PS5")
        #expect(model.madeFolders.isEmpty)
        #expect(model.alert?.title == "The folder could not be made")
        #expect(model.alert?.detail.contains("“PS5” already exists there.") == true)
    }

    @Test func renamingAFolderKeepsWhatTheTreeKnowsOfIt() async {
        model.listStyle = .tree
        await show("a.zip")
        await show("b.zip", in: home + "/old/inner")
        await model.makeFolder(in: home + "/old", named: "empty")
        let inner = try! #require(model.folders.values.first { $0.path == home + "/old/inner" })
        model.setExpanded(false, inner)
        model.tableSelection = [FolderTree.id(ofFolder: home + "/old")]

        model.askToRenameFolder(home + "/old")
        #expect(model.prompt?.kind == .renameFolder && model.prompt?.folder == home + "/old")
        await model.renameFolder(home + "/old", to: "new")
        #expect(await queue.fileCommands.last == "rename folder \(home)/old new")
        #expect(model.madeFolders == [home + "/new/empty"])
        #expect(model.collapsedFolders == [home + "/new/inner"])
        #expect(model.tableSelection == [FolderTree.id(ofFolder: home + "/new")])
        #expect(model.alert == nil)
    }

    @Test func aFolderIsNotRenamedWhileAnArchiveInItIsExtracted() async {
        model.listStyle = .tree
        let archive = await show("disc.part01.rar", in: home + "/old")
        model.perform(.extract, on: [archive.id])
        await eventually { await queue.extractionsAsked == [archive.id] }

        await model.renameFolder(home + "/old", to: "new")
        await model.rename(archive.id, to: "other.rar")
        await model.move([archive.id], into: home)
        #expect(await queue.fileCommands.isEmpty)
        #expect(model.alert?.title == "“disc.part01.rar” is being extracted")

        await queue.tell(.failed(JobError(code: "cancelled", message: "Extracting was cancelled.")))
        await eventually { model.extractions.isEmpty }
        model.alert = nil
        await model.rename(archive.id, to: "other.rar")
        #expect(await queue.fileCommands == ["rename other.rar"])
    }

    @Test func renameIsOfferedForAnyDownloadAndSaysWhatWentWrong() async {
        let job = await show("a.zip")
        model.perform(.rename, on: [job.id])
        #expect(model.prompt?.kind == .rename && model.prompt?.ids == [job.id])
        await model.rename(job.id, to: "b.zip")
        #expect(await queue.fileCommands == ["rename b.zip"])
        #expect(model.alert == nil)

        await queue.refuseFiles(with: .fileMissing("a.zip"))
        await model.rename(job.id, to: "c.zip")
        #expect(model.alert?.title == "“a.zip” could not be renamed")
        #expect(model.alert?.detail.hasPrefix("“a.zip” is no longer where it was saved.") == true)
    }

    @Test func rowsDroppedOnAFolderAreMovedIntoIt() async {
        model.listStyle = .tree
        let first = await show("a.zip")
        let second = await show("b.zip", .paused)
        let there = await show("c.zip", in: home + "/games")
        let games = try! #require(model.folders.values.first { $0.path == home + "/games" })
        model.setExpanded(false, games)

        await model.move([first.id, second.id, there.id], into: home + "/games")
        // What is in the folder already stays out of it.
        #expect(Set(await queue.fileCommands) == ["move a.zip \(home)/games", "move b.zip \(home)/games"])
        #expect(model.isExpanded(games))

        // After the first that cannot be moved the rest is left where it is.
        await queue.refuseFiles(with: .nameTaken("a.zip"))
        await model.move([first.id, second.id], into: home + "/other")
        #expect(await queue.fileCommands.count == 3)
        #expect(model.alert?.detail.contains("already exists there") == true)
    }

    @Test func moveToAsksForTheFolderForEveryKindOfDownload() async {
        let job = await show("a.zip")
        fixture.system.choices = [URL(filePath: home + "/games", directoryHint: .isDirectory)]
        model.perform(.setLocation, on: [job.id])
        await eventually { await queue.fileCommands == ["move a.zip \(home)/games"] }
        #expect(fixture.system.asked.first?.kind == .folder)
    }
}
