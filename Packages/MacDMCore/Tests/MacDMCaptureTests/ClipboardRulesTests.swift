import Foundation
import MacDMModels
import Testing
@testable import MacDMCapture

private let now = Date(timeIntervalSince1970: 1_000_000)
private let hash = "0123456789abcdef0123456789abcdef01234567"

private func settings(_ change: (inout MacDMModels.Settings) -> Void = { _ in }) -> MacDMModels.Settings {
    var value = MacDMModels.Settings()
    change(&value)
    return value
}

private func found(_ text: String, _ value: MacDMModels.Settings = settings(), existing: Set<URL> = []) -> [String] {
    var rules = ClipboardRules()
    return rules.qualifying(in: text, settings: value, existing: existing, now: now).map(\.absoluteString)
}

@Test func listedExtensionsQualifyAndPagesDoNot() {
    #expect(found("https://example.com/a.zip") == ["https://example.com/a.zip"])
    #expect(found("see HTTPS://example.com/A.ZIP?token=1.") == ["HTTPS://example.com/A.ZIP?token=1"])
    #expect(found("https://example.com/page.html").isEmpty)
    #expect(found("https://example.com/").isEmpty)
    #expect(found("ftp://example.com/a.zip").isEmpty)
    #expect(found("just words").isEmpty)
}

@Test func torrentFilesQualifyAndStreamsOnlyWhenSwitchedOn() {
    let value = settings { $0.captureExtensions = [] }
    #expect(found("https://example.com/x.torrent", value).count == 1)
    for name in ["v.m3u8", "v.mpd"] {
        #expect(found("https://example.com/\(name)", value).count == (Features.streamingVideo ? 1 : 0))
        #expect(found("https://example.com/\(name)").count == (Features.streamingVideo ? 1 : 0))
    }
}

@Test func numberedVolumesFollowTheirArchiveType() {
    for name in ["a.r05", "a.part02.rar", "a.7z.001", "a.zip.001", "a.z01"] {
        #expect(found("https://example.com/\(name)").count == 1, "\(name)")
    }
    #expect(found("https://example.com/a.001").isEmpty)
    #expect(found("https://example.com/a.r05", settings { $0.captureExtensions = ["zip"] }).isEmpty)
}

@Test func allowedAndBlockedSites() {
    let allowed = settings { $0.captureAllowedSites = ["Example.com"] }
    #expect(found("https://example.com/page", allowed).count == 1)
    #expect(found("https://other.example.org/page", allowed).isEmpty)
    let blocked = settings {
        $0.captureAllowedSites = ["example.com"]
        $0.captureBlockedSites = ["example.com"]
    }
    #expect(found("https://EXAMPLE.com/a.zip", blocked).isEmpty)
}

@Test func aListedSiteCoversItsSubdomainsAsInTheBrowser() {
    let allowed = settings { $0.captureAllowedSites = ["*.Example.com."] }
    #expect(found("https://cdn.example.com/page", allowed).count == 1)
    #expect(found("https://notexample.com/page", allowed).isEmpty)
    #expect(found("https://example.com.evil.org/page", allowed).isEmpty)
    let blocked = settings { $0.captureBlockedSites = ["example.com"] }
    #expect(found("https://dl.cdn.example.com/a.zip", blocked).isEmpty)
    #expect(found("https://example.org/a.zip", blocked).count == 1)
    #expect(!CaptureRules.isListed(host: "example.com", in: ["", " ", ".", "*."]))
    #expect(!CaptureRules.isListed(host: "", in: ["example.com"]))
}

@Test func magnetLinksQualifyRegardlessOfTheExtensionList() {
    let value = settings { $0.captureExtensions = [] }
    let magnet = "magnet:?xt=urn:btih:\(hash)&dn=a.iso&tr=http%3A%2F%2Ftracker.example.com%2Fannounce"
    // Only the magnet link comes out, not a piece of its tracker address.
    #expect(found(magnet, value) == [magnet])
    #expect(found("here: \(magnet).", value) == [magnet])
    #expect(found("magnet:?xt=urn:btih:ABCDEFGHIJKLMNOPQRSTUVWXYZ234567", value).count == 1)
    #expect(found("magnet:?xt=urn:btih:short", value).isEmpty)
    // Version 2 alone, and both. A hybrid is the same link whichever comes first.
    let long = String(repeating: "0f", count: 32)
    #expect(found("magnet:?xt=urn:btmh:1220\(long)&dn=a", value).count == 1)
    #expect(found("magnet:?xt=urn:btmh:1220\(long.dropLast())", value).isEmpty && found("magnet:?xt=urn:btmh:1114\(long)", value).isEmpty)
    #expect(found("magnet:?xt=urn:btmh:1220\(long)&xt=urn:btih:\(hash) magnet:?xt=urn:btih:\(hash)&xt=urn:btmh:1220\(long)", value).count == 1)
    #expect(found("magnet:?dn=nothing", value).isEmpty)
}

@Test func existingJobsAreNotOffered() throws {
    let url = try #require(URL(string: "https://example.com/a.zip"))
    #expect(found("https://user:secret@example.com/a.zip", existing: [url]).isEmpty)
    let magnet = try #require(URL(string: "magnet:?xt=urn:btih:\(hash)"))
    #expect(found("magnet:?xt=urn:btih:\(hash.uppercased())&dn=x", existing: [magnet]).isEmpty)
}

@Test func longTextIsIgnored() {
    let link = " https://example.com/a.zip"
    #expect(found(String(repeating: "x", count: 4_096 - link.count) + link).count == 1)
    #expect(found(String(repeating: "x", count: 4_097 - link.count) + link).isEmpty)
}

@Test func anOfferedLinkIsNotOfferedAgainForADay() {
    var rules = ClipboardRules()
    let value = settings()
    let text = "https://example.com/a.zip"
    func ask(_ seconds: TimeInterval) -> Int {
        rules.qualifying(in: text, settings: value, existing: [], now: now.addingTimeInterval(seconds)).count
    }
    #expect(ask(0) == 1)
    #expect(ask(60) == 0)
    #expect(ask(86_399) == 0)
    #expect(ask(86_400) == 1)
}

@Test func onlyTheLastFiftyAreRemembered() {
    var rules = ClipboardRules()
    let value = settings()
    func ask(_ index: Int) -> Int {
        rules.qualifying(in: "https://example.com/\(index).zip", settings: value, existing: [], now: now).count
    }
    for index in 0...50 { #expect(ask(index) == 1) }
    #expect(ask(50) == 0)
    #expect(ask(0) == 1)
}

@Test func fuzzedTextNeverTraps() {
    var generator = SystemRandomNumberGenerator()
    let pieces = ["magnet:?", "xt=", "urn:btih:", hash, "&", "http://", "://", " ", "%", "\u{0}", "é", ".zip", "?", "#"]
    var rules = ClipboardRules()
    for _ in 0..<2_000 {
        let text = (0..<Int.random(in: 0...12, using: &generator))
            .map { _ in pieces.randomElement(using: &generator) ?? "" }.joined()
        _ = rules.qualifying(in: text, settings: settings(), existing: [], now: now)
    }
}
