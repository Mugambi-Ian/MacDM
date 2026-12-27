import Foundation
import MacDMModels
import Testing
import UniformTypeIdentifiers
@testable import MacDM

@MainActor
struct InputTests {
    @Test func linkFiles() throws {
        let webloc = try PropertyListSerialization.data(
            fromPropertyList: ["URL": "https://a.example.com/x"], format: .xml, options: 0)
        #expect(LinkInput.urls(inData: webloc, pathExtension: "webloc").count == 1)
        let shortcut = Data("[InternetShortcut]\r\nURL=https://a.example.com/y\r\n".utf8)
        #expect(LinkInput.urls(inData: shortcut, pathExtension: "url").map(\.lastPathComponent) == ["y"])
        let text = Data("see https://a.example.com/1 and https://a.example.com/2.".utf8)
        #expect(LinkInput.urls(inData: text, pathExtension: "txt").count == 2)
        #expect(LinkInput.urls(inData: Data("garbage".utf8), pathExtension: "webloc").isEmpty)
    }

    @Test func openedWeblocFileAndOtherSchemes() throws {
        let file = FileManager.default.temporaryDirectory.appending(path: "\(UUID().uuidString).webloc")
        defer { try? FileManager.default.removeItem(at: file) }
        try PropertyListSerialization.data(
            fromPropertyList: ["URL": "https://a.example.com/x"], format: .binary, options: 0).write(to: file)
        let macdm = URL(string: "macdm://add?url=x")!
        #expect(LinkInput.urls(opened: [file, macdm]).map(\.absoluteString) == ["https://a.example.com/x"])
    }

    @Test func clipboardOpensTheSheetPrefilled() {
        let fixture = Fixture()
        fixture.system.pasteboard = "a https://a.example.com/1\nhttps://a.example.com/2"
        fixture.model.addFromClipboard()
        #expect(fixture.model.addRequest?.urls.count == 2)
        #expect(fixture.model.addRequest?.origin == .clipboard)
    }

    @Test func draggedRowsCarryTheirFileOnlyWhenComplete() throws {
        let file = FileManager.default.temporaryDirectory.appending(path: "\(UUID().uuidString).zip")
        defer { try? FileManager.default.removeItem(at: file) }
        try Data("x".utf8).write(to: file)
        var job = Fixture().job("a.zip")
        job.finalPath = file.path
        let complete = JobTable.itemProvider(for: job).registeredTypeIdentifiers
        #expect(complete.contains("public.file-url"))
        #expect(complete.contains(UTType.macdmJob.identifier))
        job.status = .paused
        #expect(JobTable.itemProvider(for: job).registeredTypeIdentifiers == [UTType.macdmJob.identifier])
    }

    @Test func wording() {
        #expect(RemovalWording.title(3) == "Remove 3 downloads?")
        #expect(QuitWording.title(active: 1) == "1 download is in progress." && QuitWording.title(active: 3) == "3 downloads are in progress.")
        #expect(QuitWording.detail(active: 3, nonResumable: 1)
            == "They will resume when you open MacDM again. 1 download cannot be resumed and will restart.")
        #expect(StatusBar.activity(QueueSummary()) == "No active downloads")
        #expect(Format.speed(nil) == "—")
        #expect(Format.percent(0.9999) == "99%")
    }
}
