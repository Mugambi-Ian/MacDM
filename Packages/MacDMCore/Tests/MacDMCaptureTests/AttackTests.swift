import Foundation
import MacDMModels
import Testing
@testable import MacDMCapture

private let simpleBody = #"{"jobs":[{"url":"https://example.com/file.zip"}]}"#

/// Ideas for getting past the server that spec/07 section 8 does not list.
@Suite struct AttackTests {
    /// What a page can send without a preflight. Each lacks the type or the token; most lack both.
    @Test(arguments: ["text/plain", "application/x-www-form-urlencoded", "multipart/form-data; boundary=x",
                      "application/jsonp", "text/plain; application/json", nil])
    func crossSiteFormPostIsRefused(type: String?) async throws {
        let h = try await Harness()
        #expect(try await h.send(h.request("POST", "/v1/jobs", type: type, body: simpleBody))?.status == 400)
        #expect(await h.handler.submitted.isEmpty)
        #expect(try await h.send(h.request("POST", "/v1/jobs", type: "Application/JSON; charset=utf-8",
                                           body: simpleBody))?.status == 201)
    }

    /// Ten images on a web page would otherwise lock the extension out for a minute, again and again.
    @Test func pageCannotTripTheLockOut() async throws {
        let h = try await Harness()
        for index in 0..<80 {
            let fetch = index.isMultiple(of: 2)
                ? ["Sec-Fetch-Site: cross-site", "Sec-Fetch-Mode: no-cors"]
                : ["Sec-Fetch-Site: cross-site", "Sec-Fetch-Mode: navigate"]
            #expect(try await h.send(h.request("GET", "/v1/status", token: .some(nil), headers: fetch))?.status == 403)
            #expect(try await h.send(h.request("GET", "/v1/status", token: .some(nil), origin: "https://evil.example"))?
                .status == 403)
        }
        #expect(try await h.send(h.request("GET", "/v1/status"))?.status == 200)
        // An extension's own fetch, and an address the owner typed.
        #expect(try await h.send(h.request("GET", "/v1/status", headers: ["Sec-Fetch-Site: cross-site", "Sec-Fetch-Mode: cors"]))?
            .status == 200)
        #expect(try await h.send(h.request("GET", "/v1/ping", token: .some(nil),
                                           headers: ["Sec-Fetch-Site: none", "Sec-Fetch-Mode: navigate"]))?.status == 200)
    }

    @Test func sixtyRequestsAMinute() async throws {
        let h = try await Harness()
        for _ in 0..<60 { #expect(try await h.send(h.request("GET", "/v1/ping"))?.status == 200) }
        #expect(try await h.send(h.request("GET", "/v1/ping"))?.status == 429)
        let refused = try await h.send(h.request("GET", "/v1/status", origin: "chrome-extension://abc"))
        #expect(refused?.status == 429)
        #expect(refused?.headers["access-control-allow-origin"] == "chrome-extension://abc")
        await h.clock.advance(by: .seconds(60))
        #expect(try await h.send(h.request("GET", "/v1/ping"))?.status == 200)
    }

    @Test func secondRequestOnTheConnectionIsNeverRead() async throws {
        let h = try await Harness()
        let smuggled = h.request("POST", "/v1/jobs", body: simpleBody)
        #expect(try await h.send(h.request("GET", "/v1/ping") + smuggled)?.status == 200)
        // The same behind a body whose length was understated.
        var understated = String(decoding: h.request("POST", "/v1/jobs/\(UUID())/pause"), as: UTF8.self)
        understated += String(decoding: smuggled, as: UTF8.self)
        #expect(try await h.send(Data(understated.utf8))?.status == 404)
        #expect(await h.handler.submitted.isEmpty)
    }

    /// Each could be read one way here and another way elsewhere.
    @Test(arguments: [
        "Content-Length: 5", "Transfer-Encoding: chunked", "transfer-encoding: identity", "Transfer-Encoding : chunked",
        "Host: 127.0.0.1", "Authorization: Bearer x", "Origin: null\r\nOrigin: chrome-extension://abc",
        "Content-Type: text/plain", "Upgrade: websocket", "Expect: 100-continue", "X: a\r\n folded", "X: a\nY: b",
        "X: a\rY: b", "X: a\u{0}b", "X Y: 1", ": empty", "no colon", "Tränen: 1",
    ])
    func ambiguousHeadersAreClosed(line: String) async throws {
        let h = try await Harness()
        #expect(try await h.send(h.request("POST", "/v1/jobs", headers: [line], body: simpleBody)) == nil)
        #expect(await h.handler.submitted.isEmpty)
    }

    @Test(arguments: [
        "GET  /v1/ping HTTP/1.1", "GET /v1/ping HTTP/1.0", "GET /v1/ping HTTP/2.0", "GET /v1/ping", "get /v1/ping HTTP/1.1",
        "GET http://127.0.0.1/v1/ping HTTP/1.1", "GET * HTTP/1.1", "CONNECT evil.example:443 HTTP/1.1",
        "GET /v1/ping#x HTTP/1.1", "GET /v1/ping HTTP/1.1 ", " GET /v1/ping HTTP/1.1", "GET /v1/p\ting HTTP/1.1",
        "GET /v1/pïng HTTP/1.1", "",
    ])
    func oddRequestLinesAreClosed(line: String) async throws {
        let h = try await Harness()
        let host = "Host: 127.0.0.1:\(h.port)\r\n\r\n"
        #expect(try await h.send(Data("\(line)\r\n\(host)".utf8)) == nil)
    }

    @Test func pathTricksFindNothing() async throws {
        let h = try await Harness()
        for path in ["/v1/%70ing", "/v1/../v1/ping", "//v1/ping", "/v1//ping", "/v1/ping/", "/v1/ping?x=1", "/V1/ping",
                     "/v1/ping;a", "/v1/./ping", "/", "/v2/ping", "/v1/jobs?state=active&x=1", "/v1/jobs/../status",
                     "/v1/jobs/x/pause", "/v1/jobs/%2e%2e/pause", "/ping"] {
            // Only the exact ping target is free of the token.
            #expect(try await h.send(h.request("GET", path))?.status == 404, "\(path)")
        }
        #expect(try await h.send(h.request("GET", "/v1/ping?x=1", token: .some(nil)))?.status == 401)
        #expect(try await h.send(h.request("GET", "/v1/nothing", token: .some(nil)))?.status == 401)
    }

    @Test(arguments: ["PUT", "DELETE", "HEAD", "TRACE", "PATCH", "ANYTHING"])
    func otherMethodsAreRefused(method: String) async throws {
        let h = try await Harness()
        #expect(try await h.send(h.request(method, "/v1/status"))?.status == 405)
    }

    @Test func tokenIsAcceptedInOnePlaceOnly() async throws {
        let h = try await Harness()
        let raw = "GET /v1/status HTTP/1.1\r\nHost: 127.0.0.1:\(h.port)\r\n"
        for header in ["Authorization: \(h.token)", "Authorization: Basic \(h.token)", "Authorization: Bearer",
                       "Authorization: Bearer \(h.token)x", "Authorization: Bearer \(h.token.dropLast())",
                       "Cookie: token=\(h.token)", "X-Token: \(h.token)"] {
            #expect(try await h.send(Data("\(raw)\(header)\r\n\r\n".utf8))?.status == 401, "\(header.prefix(20))")
        }
    }

    /// The answer must survive although the client is still sending.
    @Test func refusalIsReadableWhileABodyIsStillArriving() async throws {
        let h = try await Harness()
        let body = String(repeating: "x", count: 200 * 1024)
        for _ in 0..<9 {
            #expect(try await h.send(h.request("POST", "/v1/jobs", token: .some(nil), body: body))?.status == 401)
        }
    }

    @Test func openConnectionsAreLimited() async throws {
        let h = try await Harness()
        let port = h.port, limit = CaptureServer.maximumConnections
        let idle = try await blocking { Boxed(try (0..<limit).map { _ in try RawSocket(port: port) }) }
        #expect(await eventually { await h.server.openConnections == limit })
        #expect(try await h.send(h.request("GET", "/v1/ping")) == nil)
        // Idle connections are cut by the read timeout, which makes room again.
        #expect(await eventually { h.clock.sleeperCount == limit })
        await h.clock.advance(by: .seconds(5))
        #expect(await eventually { await h.server.openConnections == 0 })
        #expect(try await h.send(h.request("GET", "/v1/ping"))?.status == 200)
        withExtendedLifetime(idle) {}
    }

    @Test func browserNamesAreCleanedAndLimited() async throws {
        let h = try await Harness()
        let job = #"{"url":"https://example.com/a"}"#
        #expect(try await h.post(job, extra: #","browser":" Arc\n\u0000""#)?.status == 201)
        #expect(Array(await h.server.lastSeen().keys) == ["Arc"])
        #expect(try await h.post(job, extra: #","browser":"""#)?.status == 201)
        #expect(await h.server.lastSeen().count == 1)
        for index in 0..<40 { _ = try await h.post(job, extra: ",\"browser\":\"b\(index)\"") }
        #expect(await h.server.lastSeen().count == CaptureServer.maximumBrowsers)
        #expect(await h.server.lastSeen()["b39"] != nil)
        // A refused request leaves no trace.
        _ = try await h.send(h.request("POST", "/v1/jobs", token: .some(nil),
                                       body: #"{"jobs":[\#(job)],"browser":"Ghost"}"#))
        #expect(await h.server.lastSeen()["Ghost"] == nil)
    }
}
