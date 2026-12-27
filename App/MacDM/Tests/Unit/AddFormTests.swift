import Foundation
import MacDMModels
import Testing
@testable import MacDM

@MainActor
struct AddFormTests {
    private func form(_ text: String) -> AddForm {
        let form = AddForm(request: AddRequest(), defaultDirectory: "/nonexistent/downloads")
        form.linkText = text
        return form
    }

    private let three = "https://a.example.com/f.iso\nhttps://b.example.com/f.iso\nhttps://c.example.com/f.iso"

    @Test func U4_threeLinksAsMirrorsMakeOneJobWithTwoMirrors() async {
        let fixture = Fixture()
        let form = form(three)
        form.asMirrors = true
        let drafts = form.drafts()
        #expect(drafts.count == 1)
        #expect(drafts.first?.mirrors.count == 2)
        #expect(await form.submit(drafts, to: fixture.queue))
        let jobs = await fixture.queue.allJobs()
        #expect(jobs.count == 1)
        #expect(jobs.first?.sources.map(\.role) == [.primary, .mirror, .mirror])
    }

    @Test func separateDownloadsByDefault() {
        #expect(form(three).drafts().count == 3)
    }

    @Test func invalidLinesAreListedAndLeftOut() {
        let parsed = AddForm.parse("https://a.example.com/x\n\nexample.com\nftp://a.example.com/x\nhttps://a b\n")
        #expect(parsed.urls.count == 1)
        #expect(parsed.invalid == ["example.com", "ftp://a.example.com/x", "https://a b"])
    }

    @Test func secretsAndReservedHeadersStayOutOfTheRequest() {
        let form = form("https://a.example.com/x")
        form.headers = [
            AddForm.Header(name: "X-Token", value: "1"), AddForm.Header(name: "Cookie", value: "c"),
            AddForm.Header(name: "Range", value: "r"), AddForm.Header(name: "Bad", value: "a\nb"),
        ]
        form.user = "u"
        form.password = "p"
        let draft = form.drafts()[0]
        #expect(draft.request.headers.map(\.name) == ["X-Token"])
        #expect(draft.secrets.authorization == JobSecrets.basic(user: "u", password: "p"))
    }

    @Test func hashAndLimitAreCheckedBeforeAdding() {
        let form = form("https://a.example.com/x")
        form.sha256 = "abc"
        #expect(!form.canAdd)
        form.sha256 = String(repeating: "A", count: 64)
        #expect(form.drafts().first?.expectedSHA256 == String(repeating: "a", count: 64))
        form.speedLimit = "1,5"
        form.speedUnit = .megabytes
        #expect(form.drafts().first?.speedLimit == 1_500_000)
        form.speedLimit = "-1"
        #expect(!form.canAdd)
    }

    @Test func duplicatesAreReportedThenDownloadedAgainOnRequest() async {
        let fixture = Fixture()
        let form = form("https://a.example.com/x.bin")
        #expect(await form.submit(form.drafts(), to: fixture.queue))
        #expect(await !form.submit(form.drafts(), to: fixture.queue))
        #expect(form.duplicates.count == 1)
        #expect(await form.downloadAgain(fixture.queue))
        #expect(await fixture.queue.allJobs().count == 2)
    }

    @Test func probeShowsTheResultOrTheError() async {
        let fixture = Fixture()
        let good = form("https://a.example.com/x.bin")
        await good.runProbe(fixture.queue, delay: .zero)
        guard case .result(let result) = good.probe else { Issue.record("no result"); return }
        #expect(result.fileName == "x.bin")
        #expect(good.drafts().first?.expectedSize == result.total)
        let bad = form("https://a.example.com/expired.bin")
        await bad.runProbe(fixture.queue, delay: .zero)
        guard case .failed = bad.probe else { Issue.record("no error"); return }
        #expect(bad.canAdd, "a failed probe never blocks adding")
    }

    /// A web page chose the address, so nothing is sent to it before the owner asks.
    @Test func aLinkFromTheURLSchemeIsNotCheckedUntilAsked() async {
        let fixture = DesktopFixture()
        let url = URL(string: "https://a.example.com/x.bin")!
        let form = AddForm(request: AddRequest(urls: [url], origin: .urlScheme), defaultDirectory: "/nonexistent")
        #expect(form.offersCheck && form.probeTarget == nil && form.canAdd)
        await form.runProbe(fixture.queue, delay: .zero)
        #expect(await fixture.queue.probes == 0)
        #expect(form.probe == .idle)

        form.mayCheck = true
        #expect(!form.offersCheck && form.probeTarget == url)
        await form.runProbe(fixture.queue, delay: .zero)
        #expect(await fixture.queue.probes == 1)
        for origin in [JobOrigin.manual, .clipboard, .dragDrop, .service] {
            #expect(AddForm(request: AddRequest(urls: [url], origin: origin), defaultDirectory: "/nonexistent").mayCheck)
        }
    }

    @Test func recentFoldersKeepFiveNewestFirst() {
        var stored = ""
        for folder in ["1", "2", "3", "4", "5", "6", "3"] { stored = RecentFolders.adding(folder, to: stored) }
        #expect(RecentFolders.list(stored) == ["3", "6", "5", "4", "2"])
    }
}
