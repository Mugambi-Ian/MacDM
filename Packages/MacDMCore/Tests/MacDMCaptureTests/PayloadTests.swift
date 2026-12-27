import Foundation
import MacDMModels
import Testing
@testable import MacDMCapture

@Suite struct PayloadTests {
    private func payload(_ job: String, extra: String = "") throws -> JobsPayload {
        try JobsPayload(Data("{\"jobs\":[\(job)]\(extra)}".utf8))
    }

    private func draft(_ fields: String) throws -> JobDraft {
        try #require(try payload("{\"url\":\"https://example.com/a.zip\",\(fields)}").drafts.first)
    }

    @Test(arguments: ["", "{}", "[]", #"{"jobs":[]}"#, #"{"jobs":{}}"#, #"{"jobs":[{}]}"#, #"{"jobs":[{"url":5}]}"#, "{\"jobs\":[",
                      #"{"jobs":[{"url":"https://a.example/"}],"confirm":"yes"}"#])
    func malformedBodies(text: String) {
        #expect(throws: JobsPayload.Failure.malformed) { try JobsPayload(Data(text.utf8)) }
    }

    @Test func otherEncodingsAndDeepNestingAreRefused() throws {
        let sound = #"{"jobs":[{"url":"https://a.example/"}]}"#
        _ = try JobsPayload(Data(sound.utf8))
        #expect(throws: JobsPayload.Failure.malformed) { try JobsPayload(#require(sound.data(using: .utf16))) }
        let deep = String(repeating: "[", count: 250_000)
        #expect(throws: JobsPayload.Failure.malformed) { try JobsPayload(Data(deep.utf8)) }
        #expect(throws: JobsPayload.Failure.malformed) { try JobsPayload(Data("{\"jobs\":\(deep)".utf8)) }
    }

    @Test func limits() throws {
        func jobs(_ count: Int) -> String {
            Array(repeating: #"{"url":"https://example.com/a"}"#, count: count).joined(separator: ",")
        }
        #expect(try payload(jobs(200)).drafts.count == 200)
        #expect(throws: JobsPayload.Failure.tooLarge) { try payload(jobs(201)) }

        func text(_ count: Int) -> String { String(repeating: "a", count: count) }
        _ = try draft("\"userAgent\":\"\(text(8192))\"")
        for field in ["filename", "referrer", "mime", "userAgent", "finalUrl", "kind"] {
            #expect(throws: JobsPayload.Failure.tooLarge) { try draft("\"\(field)\":\"\(text(8193))\"") }
        }
        #expect(throws: JobsPayload.Failure.tooLarge) { try draft("\"headers\":[[\"A\",\"\(text(8193))\"]]") }
        #expect(throws: JobsPayload.Failure.tooLarge) { try payload("{\"url\":\"https://example.com/\(text(8192))\"}") }
        #expect(try draft("\"cookies\":\"\(text(16384))\"").secrets.cookie?.count == 16384)
        #expect(throws: JobsPayload.Failure.tooLarge) { try draft("\"cookies\":\"\(text(16385))\"") }
        let many = Array(repeating: #"["A","b"]"#, count: 65).joined(separator: ",")
        #expect(throws: JobsPayload.Failure.tooLarge) { try draft("\"headers\":[\(many)]") }
    }

    /// Any of these would add headers to MacDM's own request to the download server.
    @Test(arguments: [#""userAgent":"a\r\nX: 1""#, #""cookies":"a=1\nX: 1""#, #""headers":[["A","b\r\nX: 1"]]"#,
                      #""headers":[["A: 1\r\nB","x"]]"#, #""headers":[["","x"]]"#, #""headers":[["A B","x"]]"#,
                      #""headers":[["A"]]"#, #""headers":[["A","b","c"]]"#, #""finalUrl":"https://e.example/\r\nX""#])
    func headerInjectionIsRefused(fields: String) {
        #expect(throws: JobsPayload.Failure.malformed) { try draft(fields) }
    }

    @Test func secretsAreRoutedAwayFromTheRequest() throws {
        let draft = try draft("""
            "cookies":"a=1","headers":[["cookie","b=2"],["AUTHORIZATION","Bearer t"],["Proxy-Authorization","p"],["Host","evil"],
            ["Range","bytes=0-1"],["Accept-Encoding","gzip"],["Transfer-Encoding","chunked"],["Content-Length","5"],
            ["User-Agent","UA"],["Referer","https://example.com/r"],["X-Keep","1"],["X-Empty",""]]
            """)
        #expect(draft.secrets.cookie == "a=1" && draft.secrets.authorization == "Bearer t")
        #expect(draft.request.headers == [HTTPHeader(name: "X-Keep", value: "1")])
        #expect(draft.request.userAgent == "UA")
        #expect(draft.request.referer?.absoluteString == "https://example.com/r")
        #expect(!"\(draft)".contains("a=1") && !"\(draft)".contains("Bearer t"))
    }

    @Test func userInfoLeavesEveryAddress() throws {
        let text = #"{"url":"https://u:p@example.com/a","finalUrl":"https://u:p@cdn.example/a","referrer":"https://u:p@example.com/"}"#
        let draft = try #require(try payload(text).drafts.first)
        #expect(draft.url.absoluteString == "https://example.com/a")
        #expect(draft.resolvedURL?.absoluteString == "https://cdn.example/a")
        #expect(draft.request.referer?.absoluteString == "https://example.com/")
        #expect(draft.secrets.authorization == JobSecrets.basic(user: "u", password: "p"))
    }

    @Test func looseFieldsAreTidied() throws {
        #expect(try draft(#""size":-1"#).expectedSize == nil)
        #expect(try draft(#""size":null,"cookies":"","userAgent":"","mime":"""#).secrets.isEmpty)
        #expect(try draft(#""referrer":"about:blank""#).request.referer == nil)
        #expect(try draft(#""filename":"../../Library/evil.zip""#).name == "evil.zip")
        #expect(try draft(#""filename":"..""#).name == FileName.fallback)
        #expect(try draft(#""filename":"""#).name == nil)
        #expect(try draft(#""filename":"a\u202egpj.exe""#).name == "agpj.exe")
        // The owner may download from a machine at home.
        #expect(try payload(#"{"url":"http://192.168.1.5/a"}"#).drafts.count == 1)
        #expect(try payload(#"{"url":"HTTP://127.0.0.1:9/a"}"#).drafts.count == 1)
    }

    @Test func kinds() throws {
        #expect(try draft(#""kind":"http""#).kind == .http)
        for kind in [JobKind.hls, .dash] {
            if Features.streamingVideo {
                #expect(try draft("\"kind\":\"\(kind.rawValue)\"").kind == kind)
            } else {
                #expect(throws: JobsPayload.Failure.streamingUnavailable) { try draft("\"kind\":\"\(kind.rawValue)\"") }
            }
        }
        #expect(try draft(#""size":1"#).kind == nil)
        for kind in ["HLS", "", "magnet", "file"] {
            #expect(throws: JobsPayload.Failure.malformed) { try draft("\"kind\":\"\(kind)\"") }
        }
        // `JobKind` has no torrent case yet; this follows once it does.
        let torrent = try draft(#""kind":"torrent""#)
        #expect(torrent.kind == JobKind(rawValue: "torrent") && torrent.mimeType == "application/x-bittorrent")
    }

    @Test func magnetNeedsTheTorrentKind() throws {
        let magnet = "magnet:?xt=urn:btih:0123456789abcdef0123456789abcdef01234567&dn=x"
        #expect(try payload("{\"url\":\"\(magnet)\",\"kind\":\"torrent\"}").drafts.first?.url.absoluteString == magnet)
        for kind in ["http"] + (Features.streamingVideo ? ["hls", "dash"] : []) {
            #expect(throws: JobsPayload.Failure.malformed) { try payload("{\"url\":\"\(magnet)\",\"kind\":\"\(kind)\"}") }
        }
        for url in ["file:///x.torrent", "data:,x", "blob:https://x/1", "javascript:1"] {
            #expect(throws: JobsPayload.Failure.malformed) { try payload("{\"url\":\"\(url)\",\"kind\":\"torrent\"}") }
        }
    }
}

@Suite struct CaptureRulesTests {
    @Test(arguments: [
        ("a.zip", ["zip"], true), ("A.ZIP", ["zip"], true), ("a.zip", [".Zip"], true), ("a.zip", ["rar"], false),
        ("a.r00", ["rar"], true), ("a.r123", ["rar"], true), ("a.r00", ["zip"], false), ("a.part2.rar", ["rar"], true),
        ("a.7z.001", ["7z"], true), ("a.7z.001", ["zip"], false), ("a.zip.002", ["zip"], true), ("a.z01", ["zip"], true),
        ("a.001", ["rar", "7z", "zip"], false), ("a.001", ["001"], true), ("a.tar.gz", ["tar.gz"], true),
        (".zip", ["zip"], false), ("zip", ["zip"], false), ("a.", [""], false), ("a.zip", [], false), ("", ["zip"], false),
    ])
    func matching(name: String, extensions: [String], expected: Bool) {
        #expect(CaptureRules.matches(fileName: name, extensions: extensions) == expected)
    }

    @Test func defaultsCaptureNumberedVolumes() {
        for name in ["a.r00", "a.7z.001", "a.zip.001", "a.z01", "a.part01.rar"] {
            #expect(CaptureRules.matches(fileName: name, extensions: Settings.standardCaptureExtensions), "\(name)")
        }
    }
}
