import Foundation
@testable import MacDMCapture
import MacDMModels
import Testing
@testable import MacDM

actor FakeCapture: CaptureControlling {
    var current = CaptureListenerStatus(port: 47_611)
    var takenPorts: Set<Int> = []
    var secret = "first-token-0123456789-abcdefghij-ABCD"
    private(set) var applied: [String] = []

    func take(_ port: Int) { takenPorts.insert(port) }
    func see(_ browser: String, at date: Date) { current.lastSeen[browser] = date }

    func status() async -> CaptureListenerStatus { current }

    func apply(enabled: Bool, port: Int) async -> CaptureProblem? {
        applied.append("\(enabled) \(port)")
        guard enabled else {
            current.port = nil
            return nil
        }
        if takenPorts.contains(port) { return .portInUse(port) }
        current.port = port
        return nil
    }

    func token() async throws -> String { secret }

    func regenerateToken() async throws -> String {
        secret = "second-token-0123456789-abcdefghij-WXYZ"
        return secret
    }
}

private struct NoCapture: CaptureHandling {
    func submit(_ drafts: [JobDraft]) async -> [AddOutcome] { [] }
    func confirm(_ drafts: [JobDraft]) async {}
    func captureStatus() async -> CaptureStatus { CaptureStatus(running: 0, queued: 0, bytesPerSecond: 0) }
    func activeJobs(limit: Int) async -> [CaptureJob] { [] }
    func pauseJob(_ id: Job.ID) async -> Bool { false }
    func resumeJob(_ id: Job.ID) async -> Bool { false }
    func captureSettings() async -> Settings { Settings() }
}

@MainActor
private final class Copied {
    var texts: [String] = []
}

@MainActor
struct CaptureSettingsTests {
    private func make(_ control: FakeCapture = FakeCapture()) -> (Fixture, CaptureSettingsModel, Copied) {
        let fixture = Fixture()
        let copied = Copied()
        let capture = CaptureSettingsModel(app: fixture.model, control: control) { copied.texts.append($0) }
        return (fixture, capture, copied)
    }

    @Test(arguments: [("1024", 1_024), (" 47611 ", 47_611), ("65535", 65_535)])
    func goodPorts(_ text: String, _ port: Int) {
        #expect(PortInput.port(text) == port)
    }

    @Test(arguments: ["", "0", "80", "1023", "65536", "-1", "+2000", "4761a", "47 611", "999999999999999999999"])
    func badPorts(_ text: String) {
        #expect(PortInput.port(text) == nil)
    }

    @Test func aTakenPortKeepsTheOldOne() async {
        let control = FakeCapture()
        let (fixture, capture, _) = make(control)
        await control.take(5_000)
        #expect(await capture.commitPort("5000") == false)
        #expect(capture.portMessage == "Port 5000 is in use")
        #expect(fixture.model.settings.captureAPIPort == 47_611)
        #expect(capture.statusText == "Listening on port 47611")

        #expect(await capture.commitPort("5001"))
        #expect(capture.portMessage == nil)
        await fixture.eventuallyStored { $0.captureAPIPort == 5_001 }

        #expect(await capture.commitPort("12") == false)
        #expect(capture.portMessage != nil && fixture.model.settings.captureAPIPort == 5_001)
    }

    @Test func theSwitchStartsAndStopsTheServer() async {
        let control = FakeCapture()
        let (fixture, capture, _) = make(control)
        await capture.setEnabled(false)
        #expect(capture.statusText == "Off")
        await fixture.eventuallyStored { !$0.captureAPIEnabled }
        #expect(await capture.commitPort("5002"), "stored without starting a server that is off")
        await capture.setEnabled(true)
        #expect(capture.statusText == "Listening on port 5002")
        #expect(await control.applied == ["false 47611", "true 5002"])
    }

    @Test func theTokenIsMaskedCopiedOnRequestAndNeverStored() async throws {
        let control = FakeCapture()
        let (fixture, capture, copied) = make(control)
        await capture.refresh()
        let first = await control.secret
        #expect(capture.shownToken == "••••••••••••••••ABCD")
        #expect(copied.texts.isEmpty)
        capture.toggleReveal()
        #expect(capture.shownToken == first)
        await capture.copyToken()
        #expect(copied.texts == [first])

        await capture.regenerate()
        #expect(capture.shownToken == "••••••••••••••••WXYZ", "a new token starts hidden")
        capture.toggleReveal()
        capture.hide()
        #expect(capture.token == nil && !capture.revealsToken)

        fixture.model.setting(\.compactRows).wrappedValue = true
        await fixture.eventuallyStored { $0.compactRows }
        let stored = String(decoding: try MacDMJSON.encoder().encode(await fixture.stored()), as: UTF8.self)
        let second = await control.secret
        #expect(!stored.contains(first) && !stored.contains(second))
        #expect(TokenMask.mask("short") == String(repeating: "•", count: 16))
    }

    @Test func withoutAServerNothingIsClaimed() async {
        let fixture = Fixture()
        let capture = CaptureSettingsModel(app: fixture.model, control: UnavailableCapture()) { _ in }
        await capture.refresh()
        #expect(capture.statusText == "Not available in this build")
        #expect(capture.token == nil && capture.shownToken == "Not available")
        #expect(await capture.commitPort("5000"), "the setting can still be prepared")
    }

    @Test func browsersShowWhenTheyWereLastSeen() async {
        let control = FakeCapture()
        let (_, capture, _) = make(control)
        let now = Date(timeIntervalSince1970: 1_000_000)
        await control.see("Chrome", at: now.addingTimeInterval(-5))
        await control.see("Safari", at: now.addingTimeInterval(-120))
        await control.see("Vivaldi", at: now)
        await capture.refresh()
        #expect(capture.lastSeenText("Chrome", now: now) == "Connected (last seen just now)")
        #expect(capture.lastSeenText("Safari", now: now).contains("2 minutes ago"))
        #expect(capture.lastSeenText("Brave", now: now) == "Not seen since MacDM opened")
        #expect(capture.lastSeenText("Arc", now: now) == "Shown as Chrome")
        #expect(capture.otherBrowsers == ["Vivaldi"])
    }

    @Test(arguments: [("example.com", "example.com"), ("Example.COM.", "example.com"),
                      ("*.example.com", "example.com"), ("https://dl.example.com:8443/a/b?c=1", "dl.example.com"),
                      ("bücher.example", "xn--bcher-kva.example"), ("nas", "nas"), ("192.168.0.10", "192.168.0.10"),
                      ("http://[::1]/x", "[::1]")])
    func siteEntries(_ text: String, _ host: String) {
        #expect(SiteInput.host(text) == host)
    }

    @Test(arguments: ["", "http://", "ex*mple.com", "a..b", "me:secret@example.com", "ftp://example.com",
                      "exa%20mple.com", "*.", "/path"])
    func malformedSiteEntries(_ text: String) {
        #expect(SiteInput.host(text) == nil)
    }

    @Test func sitesAreAddedAndRemovedInTheSettingTheRulesRead() async {
        let (fixture, capture, _) = make()
        let message = capture.addSites("a.example.com, B.example.com a.example.com;bad*site", to: \.captureBlockedSites)
        #expect(message == "Not a host name: bad*site")
        #expect(fixture.model.settings.captureBlockedSites == ["a.example.com", "b.example.com"])
        #expect(capture.addSites("a.example.com", to: \.captureAllowedSites) == nil)
        #expect(capture.sitesInBothLists == ["a.example.com"])
        capture.removeSite("a.example.com", from: \.captureBlockedSites)
        await fixture.eventuallyStored {
            $0.captureBlockedSites == ["b.example.com"] && $0.captureAllowedSites == ["a.example.com"]
        }
        #expect(CaptureSettingsModel.malformed(["ok.example.com", "two words", "http://x.example.com"])
                == ["two words", "http://x.example.com"])
        // The clipboard rules must recognise what was stored.
        var rules = ClipboardRules()
        let found = rules.qualifying(in: "https://b.example.com/a.zip", settings: fixture.model.settings,
                                     existing: [], now: .now)
        #expect(found.isEmpty)
    }

    @Test func fileTypesAndMinimumSizeAreWritten() async {
        let (fixture, capture, _) = make()
        #expect(capture.setExtensions([".ZIP", "*.rar", "tar.gz", "zip"]) == nil)
        #expect(fixture.model.settings.captureExtensions == ["zip", "rar", "tar.gz"])
        #expect(capture.setExtensions(["iso", "a/b", "."]) == "Left out, not a file type: a/b, .")
        #expect(fixture.model.settings.captureExtensions == ["iso"])

        #expect(MinimumSizeInput.text(Settings().captureMinimumSize) == "5")
        #expect(capture.setMinimumSize("0.5") == nil)
        #expect(fixture.model.settings.captureMinimumSize == 524_288)
        #expect(capture.setMinimumSize("big") != nil && capture.setMinimumSize("-1") != nil)
        #expect(fixture.model.settings.captureMinimumSize == 524_288)
        #expect(capture.setMinimumSize("") == nil)
        #expect(fixture.model.settings.captureMinimumSize == 0)
        await fixture.eventuallyStored { $0.captureExtensions == ["iso"] && $0.captureMinimumSize == 0 }

        fixture.model.setting(\.clipboardWatch).wrappedValue = false
        fixture.model.setting(\.clipboardAutoAdd).wrappedValue = true
        await fixture.eventuallyStored { !$0.clipboardWatch && $0.clipboardAutoAdd }
    }

    @Test func theRealServerReportsATakenPortAndKeepsTheOldListener() async throws {
        let first = FileManager.default.temporaryDirectory.appending(path: "macdm-cap-\(UUID().uuidString)")
        let second = FileManager.default.temporaryDirectory.appending(path: "macdm-cap-\(UUID().uuidString)")
        defer {
            try? FileManager.default.removeItem(at: first)
            try? FileManager.default.removeItem(at: second)
        }
        func control(_ folder: URL) -> CaptureServerControl {
            let paths = AppPaths(dataDirectory: folder, hyperDMDirectory: folder, defaultDownloadDirectory: folder)
            return CaptureServerControl(server: CaptureServer(paths: paths, handler: NoCapture()))
        }
        let one = control(first), two = control(second)
        #expect(await one.apply(enabled: true, port: 0) == nil)
        #expect(await two.apply(enabled: true, port: 0) == nil)
        let taken = try #require(await one.status().port)
        let kept = try #require(await two.status().port)
        #expect(await two.apply(enabled: true, port: taken) == .portInUse(taken))
        #expect(await two.status().port == kept)
        #expect(try await two.token().count == 43)
        let old = try await two.token()
        #expect(try await two.regenerateToken() != old)
        _ = await one.apply(enabled: false, port: 0)
        _ = await two.apply(enabled: false, port: 0)
        #expect(await one.status().port == nil)
    }

    /// A listener that dies later is opened again once; the tab never claims a dead one.
    @Test func aListenerThatFailsLaterIsReported() async throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: "macdm-cap-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: folder) }
        let server = CaptureServer(
            paths: AppPaths(dataDirectory: folder, hyperDMDirectory: folder, defaultDownloadDirectory: folder), handler: NoCapture())
        let control = CaptureServerControl(server: server)
        #expect(await control.apply(enabled: true, port: 0) == nil)
        let first = try #require(await control.status().port)

        await server.listenerFailed(port: first)
        var reopened: Int?
        for _ in 0..<1_000 where reopened == nil {
            try await Task.sleep(for: .milliseconds(10))
            reopened = await control.status().port
        }
        await server.listenerFailed(port: try #require(reopened))
        #expect(await control.status().port == nil)
        for _ in 0..<1_000 where await control.status().problem == nil { try await Task.sleep(for: .milliseconds(10)) }
        #expect(await control.status() == CaptureListenerStatus(port: nil, problem: .failed))
        _ = await control.apply(enabled: false, port: 0)
    }
}
