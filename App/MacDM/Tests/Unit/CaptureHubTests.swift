import AppKit
import MacDMModels
import Testing
@testable import MacDM

@MainActor
struct CaptureHubTests {
    private final class Front {
        var count = 0
    }

    private func hub(_ front: Front = Front()) -> CaptureHub {
        CaptureHub(bringForward: { front.count += 1 })
    }

    private func link(_ path: String) -> URL {
        URL(string: "macdm://add?url=https%3A%2F%2Fa.example.com%2F\(path)")!
    }

    @Test func C15_addLinkOnlyOpensTheSheet() async {
        let fixture = Fixture()
        let front = Front()
        let hub = hub(front)
        hub.modelDidStart(fixture.model)
        hub.open([URL(string: "macdm://add?url=https%3A%2F%2Fa.example.com%2Fx.zip&name=y.zip"
            + "&referrer=https%3A%2F%2Fa.example.com%2F")!])
        await fixture.eventually { fixture.model.addRequest != nil }
        #expect(fixture.model.addRequest?.origin == .urlScheme)
        #expect(front.count == 1)
        #expect(await fixture.queue.allJobs().isEmpty)

        let form = AddForm(request: fixture.model.addRequest!, defaultDirectory: "/nonexistent")
        #expect(form.linkText == "https://a.example.com/x.zip")
        #expect(form.name == "y.zip")
        #expect(form.referer == "https://a.example.com/")
    }

    @Test func linksWaitForTheQueueToStart() async {
        let fixture = Fixture()
        let hub = hub()
        hub.open([link("1")])
        try? await Task.sleep(for: .milliseconds(60))
        #expect(fixture.model.addRequest == nil)
        hub.modelDidStart(fixture.model)
        await fixture.eventually { fixture.model.addRequest != nil }
    }

    @Test func givesUpWhenTheAppNeverStarts() async {
        let hub = CaptureHub(patience: .milliseconds(50), bringForward: {})
        await #expect(throws: CaptureHub.NotReady.self) { _ = try await hub.readyModel() }
    }

    @Test func anOpenSheetIsNotReplaced() async {
        let fixture = Fixture()
        let hub = hub()
        hub.modelDidStart(fixture.model)
        fixture.model.showAddSheet()
        let open = fixture.model.addRequest?.id
        await hub.handle(MacDMLink.parse(link("1"))!)
        await hub.handle(MacDMLink.parse(link("1"))!)
        await hub.handle(MacDMLink.parse(link("2"))!)
        #expect(fixture.model.addRequest?.id == open)

        fixture.model.addRequest = nil
        await fixture.eventually { fixture.model.addRequest != nil }
        #expect(fixture.model.addRequest?.urls.map(\.lastPathComponent) == ["1"])
        fixture.model.addRequest = nil
        await fixture.eventually { fixture.model.addRequest != nil }
        #expect(fixture.model.addRequest?.urls.map(\.lastPathComponent) == ["2"])
        // The repeat of the first was dropped.
        fixture.model.addRequest = nil
        try? await Task.sleep(for: .milliseconds(60))
        #expect(fixture.model.addRequest == nil)
    }

    @Test func aFloodIsBounded() async {
        let fixture = Fixture()
        let hub = hub()
        hub.modelDidStart(fixture.model)
        fixture.model.showAddSheet()
        for index in 0..<20 { await hub.handle(MacDMLink.parse(link("\(index)"))!) }
        var shown = 0
        for _ in 0..<20 {
            fixture.model.addRequest = nil
            try? await Task.sleep(for: .milliseconds(20))
            if fixture.model.addRequest != nil { shown += 1 }
        }
        #expect(shown == CaptureHub.maximumWaiting)
    }

    @Test func showSelectsTheJob() async {
        let fixture = Fixture()
        let front = Front()
        let hub = hub(front)
        hub.modelDidStart(fixture.model)
        let job = fixture.job("a.zip")
        fixture.show([job])
        fixture.model.sidebar = .failed
        await hub.handle(.show(job.id))
        #expect(fixture.model.selection == [job.id])
        #expect(fixture.model.sidebar == .all)
        await hub.handle(.show(nil))
        #expect(front.count == 2)
        #expect(fixture.model.selection == [job.id])
    }

    @Test func aClosedWindowIsOpenedAgain() async {
        let fixture = DesktopFixture()
        var opened = 0
        fixture.desktop.openWindow = { opened += 1 }
        let hub = CaptureHub()
        hub.modelDidStart(fixture.model)
        await hub.handle(.show(nil))
        #expect(opened == 1)
        await hub.handle(MacDMLink.parse(link("1"))!)
        #expect(opened == 2)
    }

    @Test func servicePasteboardYieldsWebLinks() {
        let pasteboard = NSPasteboard.withUniqueName()
        defer { pasteboard.releaseGlobally() }
        pasteboard.clearContents()
        pasteboard.setString("see https://a.example.com/1, file:///etc/passwd javascript:alert(1) "
            + "and https://a.example.com/2.\nhttps://a.example.com/1", forType: .string)
        #expect(ServiceProvider.urls(on: pasteboard).map(\.absoluteString)
            == ["https://a.example.com/1", "https://a.example.com/2"])

        pasteboard.clearContents()
        pasteboard.writeObjects([URL(string: "https://a.example.com/3")! as NSURL])
        #expect(ServiceProvider.urls(on: pasteboard).map(\.lastPathComponent) == ["3"])
    }

    @Test func serviceTextIsBoundedAndHostileInputDropped() {
        let long = "https://a.example.com/" + String(repeating: "a/", count: MacDMLink.maximumValueBytes / 2)
        #expect(ServiceProvider.urls(objects: [URL(filePath: "/etc/passwd"), URL(string: long)!], text: long).isEmpty)
        let beyond = String(repeating: " ", count: LinkInput.maximumFileBytes) + "https://a.example.com/x"
        #expect(ServiceProvider.urls(objects: [], text: beyond).isEmpty)
        let many = (0..<2_000).map { "https://a.example.com/\($0)" }.joined(separator: "\n")
        #expect(ServiceProvider.urls(objects: [], text: many).count == LinkInput.maximumLinks)
        #expect(ServiceProvider.urls(objects: [], text: nil).isEmpty)
    }

    @Test func serviceReportsAnEmptySelectionAndOpensTheSheet() async {
        let fixture = Fixture()
        let hub = hub()
        hub.modelDidStart(fixture.model)
        let provider = ServiceProvider(hub: hub)
        let pasteboard = NSPasteboard.withUniqueName()
        defer { pasteboard.releaseGlobally() }
        var message = "" as NSString

        pasteboard.clearContents()
        pasteboard.setString("nothing here", forType: .string)
        provider.downloadWithMacDM(pasteboard, userData: nil, error: &message)
        #expect(message.length > 0)

        pasteboard.clearContents()
        pasteboard.setString("https://a.example.com/x", forType: .string)
        provider.downloadWithMacDM(pasteboard, userData: nil, error: &message)
        await fixture.eventually { fixture.model.addRequest != nil }
        #expect(fixture.model.addRequest?.origin == .service)
        #expect(await fixture.queue.allJobs().isEmpty)
    }
}
