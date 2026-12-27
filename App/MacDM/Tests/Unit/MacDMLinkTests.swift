import Foundation
import MacDMModels
import Testing
@testable import MacDM

struct MacDMLinkTests {
    private func parse(_ text: String) -> MacDMLink? {
        URL(string: text).flatMap(MacDMLink.parse)
    }

    /// `macdm://add` with each value fully percent-encoded, as a page using `encodeURIComponent` would.
    private func add(_ items: [(String, String)]) -> MacDMLink? {
        let allowed = CharacterSet.alphanumerics
        let query = items.map { "\($0.0)=\($0.1.addingPercentEncoding(withAllowedCharacters: allowed)!)" }
        return parse("macdm://add?" + query.joined(separator: "&"))
    }

    private func urls(_ link: MacDMLink?) -> [String] {
        if case .add(let urls, _, _) = link { urls.map(\.absoluteString) } else { [] }
    }

    @Test func showLinks() {
        let id = UUID()
        #expect(parse("macdm://show") == .show(nil))
        #expect(parse("MACDM://SHOW/") == .show(nil))
        #expect(parse("macdm://show?id=\(id.uuidString.lowercased())") == .show(id))
        #expect(parse("macdm://show?extra=1") == .show(nil))
        #expect(parse("macdm://show?id=1") == nil)
        #expect(parse("macdm://show?id=") == nil)
    }

    @Test func addWithEveryParameter() {
        let link = add([("url", "https://a.example.com/f.zip?x=1&y=%20"),
                        ("referrer", "https://a.example.com/page"), ("name", "my file.zip")])
        #expect(link == .add(urls: [URL(string: "https://a.example.com/f.zip?x=1&y=%20")!],
                             referrer: URL(string: "https://a.example.com/page"), name: "my file.zip"))
    }

    @Test func severalLinksKeepOrderDropRepeatsAndTakeNoName() {
        let link = add([("url", "https://a.example.com/1"), ("url", "http://a.example.com/2"),
                        ("url", "https://a.example.com/1"), ("name", "n")])
        #expect(urls(link) == ["https://a.example.com/1", "http://a.example.com/2"])
        if case .add(_, _, let name) = link { #expect(name == nil) }
    }

    @Test func magnetLinksNeedATopic() {
        #expect(urls(add([("url", "magnet:?xt=urn:btih:0123456789abcdef&dn=x")])).count == 1)
        #expect(add([("url", "magnet:?dn=x")]) == nil)
        #expect(add([("url", "magnet:x")]) == nil)
    }

    @Test func unknownThingsAreIgnoredAndSecretsNeverAccepted() {
        let link = add([("url", "https://a.example.com/x"), ("cookie", "a=1"), ("authorization", "Bearer t"),
                        ("headers", "X: 1"), ("confirm", "false")])
        #expect(link == .add(urls: [URL(string: "https://a.example.com/x")!], referrer: nil, name: nil))
        #expect(parse("macdm://delete?url=https%3A%2F%2Fa.example.com") == nil)
        #expect(parse("macdm://add") == nil)
        #expect(parse("macdm://add?URL=https%3A%2F%2Fa.example.com") == nil)
    }

    @Test(arguments: [
        "file:///etc/passwd", "javascript:alert(1)", "data:text/plain,x", "ftp://a.example.com/x",
        "blob:https://a.example.com/1", "macdm://add?url=x", "about:blank", "a.example.com/x", "/etc/passwd",
        "https:a.example.com", "https:///x", "https://", "http:\\\\a.example.com",
        // Embedded credentials.
        "https://user:secret@a.example.com/x", "https://user@a.example.com/x", "https://@a.example.com/x",
        "https://a.example.com\\@b.example.com/x",
        // Control characters, spaces, and invisible characters.
        "https://a.example.com/x\r\nhttps://b.example.com/y", "https://a.example.com/\u{0}", "https://a.example.com/a b",
        " https://a.example.com/x", "https://a.example.com/\u{202E}gpj.exe", "https://a.exa\u{200B}mple.com/x",
        // Percent-encoding tricks left after the one decoding.
        "https://a.example.com%00.b.example.com/x", "https://a.example.com%2F@b.example.com/",
        "https://a.example.com%0d%0a/x", "https://a%40b.example.com/x", "https%3A%2F%2Fa.example.com",
    ])
    func refusesTargets(_ target: String) {
        #expect(add([("url", target)]) == nil)
        // One bad link rejects the whole request.
        #expect(add([("url", "https://a.example.com/ok"), ("url", target)]) == nil)
    }

    @Test func refusesBadReferrerAndName() {
        let url = ("url", "https://a.example.com/x")
        #expect(add([url, ("referrer", "https://u:p@a.example.com/")]) == nil)
        #expect(add([url, ("referrer", "magnet:?xt=urn:btih:1")]) == nil)
        #expect(add([url, ("name", "a\nb")]) == nil)
        #expect(add([url, ("name", "a\u{202E}b")]) == nil)
        #expect(add([url, ("name", String(repeating: "a", count: MacDMLink.maximumNameBytes + 1))]) == nil)
        if case .add(_, _, let name) = add([url, ("name", "../../etc/x")]) {
            #expect(name?.contains("/") == false)
        } else {
            Issue.record("A name with slashes is made safe, not refused")
        }
    }

    @Test func refusesBrokenEncodingAndOddShapes() {
        #expect(parse("macdm://add?url=https%3A%2F%2Fa.example.com%2F%FF") == nil)
        #expect(parse("macdm://user@add?url=https%3A%2F%2Fa.example.com") == nil)
        #expect(parse("macdm://add:80?url=https%3A%2F%2Fa.example.com") == nil)
        #expect(parse("macdm://add/more?url=https%3A%2F%2Fa.example.com") == nil)
        #expect(parse("macdm:add?url=https%3A%2F%2Fa.example.com") == nil)
        #expect(parse("https://add?url=https%3A%2F%2Fa.example.com") == nil)
        // `+` is not a space.
        #expect(urls(parse("macdm://add?url=https%3A%2F%2Fa.example.com%2Fa+b")) == ["https://a.example.com/a+b"])
    }

    @Test func limits() {
        let long = "https://a.example.com/" + String(repeating: "a", count: MacDMLink.maximumValueBytes)
        #expect(add([("url", long)]) == nil)
        let many = (0...MacDMLink.maximumURLs).map { ("url", "https://a.example.com/\($0)") }
        #expect(add(many) == nil)
        #expect(urls(add(Array(many.dropLast()))).count == MacDMLink.maximumURLs)
        #expect(parse("macdm://show?pad=" + String(repeating: "a", count: MacDMLink.maximumLinkBytes)) == nil)
    }
}
