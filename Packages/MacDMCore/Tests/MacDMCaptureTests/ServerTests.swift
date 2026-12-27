import Foundation
import MacDMModels
import MacDMStore
import MacDMTestSupport
import OSLog
import Testing
@testable import MacDMCapture

private let simpleJob = #"{"url":"https://example.com/file.zip"}"#

@Suite struct ServerTests {
    // MARK: Acceptance cases

    @Test func C1_validPostReachesTheQueue() async throws {
        let h = try await Harness()
        let job = """
            {"url":"https://example.com/file.zip","finalUrl":"https://cdn.example.com/abc/file.zip","filename":"file.zip",
             "referrer":"https://example.com/page","mime":"application/zip","size":123456789,"userAgent":"Mozilla/5.0 Test",
             "cookies":"a=1; b=2","headers":[["X-Example","1"]],"kind":"http"}
            """
        let reply = try #require(try await h.post(job, extra: #","confirm":false,"browser":"Chrome""#))
        #expect(reply.status == 201)
        #expect(reply.json?["ids"]?.arrayValue?.count == 1)
        #expect(reply.json?["duplicates"]?.arrayValue?.isEmpty == true)
        #expect(reply.json?["rejected"] == nil)

        let draft = try #require(await h.handler.submitted.first)
        #expect(draft.url.absoluteString == "https://example.com/file.zip")
        #expect(draft.resolvedURL?.host() == "cdn.example.com")
        #expect(draft.name == "file.zip")
        #expect(draft.explicitName)
        #expect(draft.request.referer?.absoluteString == "https://example.com/page")
        #expect(draft.request.userAgent == "Mozilla/5.0 Test")
        #expect(draft.request.headers == [HTTPHeader(name: "X-Example", value: "1")])
        #expect(draft.secrets.cookie == "a=1; b=2")
        #expect(draft.expectedSize == 123_456_789)
        #expect(draft.mimeType == "application/zip")
        #expect(draft.kind == .http)
        #expect(draft.origin == .browser(name: "Chrome"))
        #expect(!draft.allowDuplicate)
        #expect(Array(await h.server.lastSeen().keys) == ["Chrome"])
    }

    @Test func C2_missingAndWrongTokensLockOutAfterTen() async throws {
        let h = try await Harness()
        for index in 0..<10 {
            let token: String? = index.isMultiple(of: 2) ? nil : String(repeating: "A", count: 43)
            #expect(try await h.send(h.request("GET", "/v1/status", token: .some(token)))?.status == 401)
        }
        #expect(try await h.send(h.request("GET", "/v1/status", token: .some(nil)))?.status == 429)
        // Everything is refused now, or guessing could go on beside valid traffic.
        #expect(try await h.send(h.request("GET", "/v1/status"))?.status == 429)
        #expect(try await h.send(h.request("GET", "/v1/ping"))?.status == 429)
        await h.clock.advance(by: .seconds(59))
        #expect(try await h.send(h.request("GET", "/v1/status"))?.status == 429)
        await h.clock.advance(by: .seconds(1))
        #expect(try await h.send(h.request("GET", "/v1/status"))?.status == 200)
    }

    @Test(arguments: ["https://evil.example", "http://127.0.0.1", "null", "file://", "chrome-extension://",
                      "chrome-extension://abc/x", "moz-extension://abc", "https://chrome-extension://abc",
                      "Chrome-Extension://abc", "chrome-extension://abc.evil.example"])
    func C3_foreignOriginIsForbiddenEvenWithTheToken(origin: String) async throws {
        let h = try await Harness()
        let reply = try #require(try await h.send(h.request("POST", "/v1/jobs", origin: origin,
                                                            body: "{\"jobs\":[\(simpleJob)]}")))
        #expect(reply.status == 403)
        #expect(!reply.hasCORSHeaders)
        #expect(await h.handler.submitted.isEmpty)
    }

    @Test func C4_foreignHostIsForbidden() async throws {
        let h = try await Harness()
        for host in ["evil.example:\(h.port)", "evil.example", "127.0.0.1", "127.0.0.1:\(h.port + 1)", "localhost",
                     "127.0.0.1:\(h.port).evil.example", "user@127.0.0.1:\(h.port)", "0.0.0.0:\(h.port)",
                     "127.1:\(h.port)", "localhost.:\(h.port)", ""] {
            #expect(try await h.send(h.request("GET", "/v1/status", host: host))?.status == 403, "\(host)")
        }
        let noHost = Data("GET /v1/ping HTTP/1.1\r\n\r\n".utf8)
        #expect(try await h.send(noHost)?.status == 403)
        for host in ["127.0.0.1:\(h.port)", "localhost:\(h.port)", "[::1]:\(h.port)"] {
            #expect(try await h.send(h.request("GET", "/v1/status", host: host))?.status == 200, "\(host)")
        }
    }

    @Test func C5_lanAddressIsRefused() async throws {
        guard let address = Self.lanAddress() else {
            try Test.cancel("This Mac has no IPv4 address other than loopback, so there is nothing to connect to.")
        }
        let h = try await Harness()
        let port = h.port
        await #expect(throws: POSIXError(.ECONNREFUSED)) {
            try await blocking { _ = try RawSocket(address: address, port: port) }
        }
        #expect(try await h.send(h.request("GET", "/v1/ping"))?.status == 200)
    }

    @Test func C6_oversizedBodyGets413() async throws {
        let h = try await Harness()
        let body = String(repeating: "x", count: 300 * 1024)
        #expect(try await h.send(h.request("POST", "/v1/jobs", body: body))?.status == 413)
        // Refused from the length alone, before any of the body arrives.
        let claim = "POST /v1/jobs HTTP/1.1\r\nHost: 127.0.0.1:\(h.port)\r\nAuthorization: Bearer \(h.token)\r\n"
            + "Content-Type: application/json\r\nContent-Length: 99999999999999999999999\r\n\r\n"
        #expect(try await h.send(Data(claim.utf8))?.status == 413)
    }

    @Test func C6_tooManyHeadersAndChunkedBodiesAreClosed() async throws {
        let h = try await Harness()
        let many = (0..<100).map { "X-\($0): 1" }
        #expect(try await h.send(h.request("GET", "/v1/ping", headers: many)) == nil)
        let chunked = "POST /v1/jobs HTTP/1.1\r\nHost: 127.0.0.1:\(h.port)\r\nAuthorization: Bearer \(h.token)\r\n"
            + "Content-Type: application/json\r\nTransfer-Encoding: chunked\r\n\r\n2\r\n{}\r\n0\r\n\r\n"
        #expect(try await h.send(Data(chunked.utf8)) == nil)
        #expect(await h.handler.submitted.isEmpty)
    }

    /// One byte a second: always busy, never finished. The seconds are those of the server's clock.
    @Test func C6_slowLorisIsClosedWithinFiveSeconds() async throws {
        let h = try await Harness()
        let request = h.request("GET", "/v1/ping"), port = h.port
        let socket = try await blocking { try RawSocket(port: port) }
        #expect(await eventually { h.clock.sleeperCount == 1 })
        for (second, byte) in request.prefix(5).enumerated() {
            #expect(await h.server.openConnections == 1, "closed after \(second) seconds")
            #expect(socket.write(Data([byte])))
            // Time for the server to read it, which must not buy the client more. If the Mac is too busy
            // for that, the test proves less but does not fail.
            try await Task.sleep(for: .milliseconds(20))
            #expect(h.clock.sleeperCount == 1)
            await h.clock.advance(by: .seconds(1))
        }
        #expect(await eventually { await h.server.openConnections == 0 })
        #expect(try await blocking { try socket.readToEnd() }.isEmpty)
    }

    @Test func C6_silentAndHalfSentBodiesTimeOut() async throws {
        let h = try await Harness()
        let half = h.request("POST", "/v1/jobs", body: "{\"jobs\":[\(simpleJob)]}").dropLast(4)
        for start in [Data(), Data(half)] {
            let port = h.port
            async let received = blocking {
                let socket = try RawSocket(port: port)
                socket.write(start)
                return try socket.readToEnd()
            }
            #expect(await eventually { h.clock.sleeperCount == 1 })
            await h.clock.advance(by: .seconds(5))
            #expect(try await received.isEmpty)
            #expect(await eventually { await h.server.openConnections == 0 })
        }
        #expect(await h.handler.submitted.isEmpty)
    }

    @Test(arguments: ["file:///etc/passwd", "javascript:alert(1)", "data:text/plain,hi", "blob:https://example.com/1",
                      "ftp://example.com/x", "magnet:?xt=urn:btih:0123456789abcdef0123456789abcdef01234567",
                      "", "example.com/file.zip", "https://", "https:///x", " https://example.com/x", "//example.com/x"])
    func C7_unacceptableAddressIsRefused(url: String) async throws {
        let h = try await Harness()
        #expect(try await h.post("{\"url\":\"\(url)\"}")?.status == 400)
        // The same address hidden as the redirect target.
        if !url.isEmpty {
            #expect(try await h.post("{\"url\":\"https://example.com/x\",\"finalUrl\":\"\(url)\"}")?.status == 400)
        }
        // One bad job spoils the request, so that nothing is added by halves.
        #expect(try await h.post("\(simpleJob),{\"url\":\"\(url)\"}")?.status == 400)
        #expect(await h.handler.submitted.isEmpty)
    }

    @Test func C8_preflight() async throws {
        let h = try await Harness()
        let ask = ["Access-Control-Request-Method: POST", "Access-Control-Request-Headers: authorization,content-type"]
        for origin in ["chrome-extension://abc", "safari-web-extension://1B2C3D4E-0000-4000-8000-000000000000"] {
            let reply = try #require(try await h.send(
                h.request("OPTIONS", "/v1/jobs", token: .some(nil), origin: origin, headers: ask)))
            #expect(reply.status == 204)
            #expect(reply.headers["access-control-allow-origin"] == origin)
            #expect(reply.headers["access-control-allow-headers"] == "Authorization, Content-Type, X-MacDM-Browser")
            #expect(reply.headers["access-control-allow-credentials"] == nil)
            #expect(reply.headers["vary"] == "Origin")
        }
        for origin in ["https://x", "null", nil] {
            let reply = try #require(try await h.send(
                h.request("OPTIONS", "/v1/jobs", token: .some(nil), origin: origin, headers: ask)))
            #expect(reply.status == 403)
            #expect(!reply.hasCORSHeaders)
        }
    }

    @Test func C9_randomBytesOnTheSocket() async throws {
        let h = try await Harness()
        let port = h.port
        try await blocking {
            var random = SeededGenerator(state: 9)
            for _ in 0..<300 {
                let bytes = Data((0..<Int.random(in: 1...600, using: &random)).map { _ in
                    UInt8.random(in: .min ... .max, using: &random)
                })
                let socket = try RawSocket(port: port)
                socket.write(bytes)
                // The clock stands still, so an unfinished line would wait for ever.
                socket.finishWriting()
                #expect(Reply(try socket.readToEnd()) == nil)
            }
        }
        #expect(await eventually { await h.server.openConnections == 0 })
        #expect(try await h.send(h.request("GET", "/v1/ping"))?.status == 200)
    }

    @Test func C10_regeneratedTokenReplacesTheOldAtOnce() async throws {
        let h = try await Harness()
        let fresh = try await h.server.regenerateToken()
        #expect(fresh != h.token)
        #expect(try await h.send(h.request("GET", "/v1/status"))?.status == 401)
        #expect(try await h.send(h.request("GET", "/v1/status", token: fresh))?.status == 200)
        #expect(try String(contentsOf: h.directory.paths.captureTokenFile, encoding: .utf8) == fresh)
    }

    /// A request let in with the old token must not finish after the token was replaced.
    @Test func C10_regenerationReachesRequestsInFlight() async throws {
        let h = try await Harness()
        let whole = h.request("POST", "/v1/jobs", body: "{\"jobs\":[\(simpleJob)]}"), port = h.port
        let socket = try await blocking {
            let socket = Boxed(try RawSocket(port: port))
            socket.value.write(whole.dropLast(5))
            return socket
        }
        #expect(await eventually { h.clock.sleeperCount == 1 })
        // Another round trip, so that the first request's head has certainly been judged.
        try await Task.sleep(for: .milliseconds(200))
        try await h.server.regenerateToken()
        let reply = try await blocking { try socket.value.exchange(Data(whole.suffix(5))) }
        #expect(reply?.status == 401)
        #expect(await h.handler.submitted.isEmpty)
    }

    @Test func C11_cookiesStayInTheSecretStoreAndOutOfTheLog() async throws {
        let directory = try TemporaryDirectory()
        let handler = StoringHandler(paths: directory.paths)
        let h = try await Harness(handler: handler)
        let marker = "crumb\(UUID().uuidString.prefix(8))"
        let reply = try await h.post("""
            {"url":"https://user:pw\(marker)@example.com/f.zip","cookies":"sid=\(marker)",
             "headers":[["Cookie","other=\(marker)"],["Authorization","Bearer \(marker)"],["X-Plain","kept"]]}
            """)
        #expect(reply?.status == 201)

        let id = try #require(await handler.ids.first)
        #expect(try handler.secrets.get(.jobCookie(id)) == "sid=\(marker)")
        #expect(try handler.secrets.get(.jobAuthorization(id)) == "Bearer \(marker)")
        try await handler.store.flush()
        let saved = try String(contentsOf: directory.paths.jobsFile, encoding: .utf8)
        #expect(saved.contains("X-Plain"))
        #expect(!saved.contains(marker))

        // Failures are the other place a value might slip into the log.
        _ = try await h.post(#"{"url":"file:///\#(marker)","cookies":"\#(marker)"}"#)
        _ = try await h.send(h.request("GET", "/v1/status", token: marker))
        _ = try await h.send(h.request("GET", "/v1/\(marker)?token=\(h.token)"))
        let log = try OSLogStore(scope: .currentProcessIdentifier)
        let entries = try log.getEntries(matching: NSPredicate(format: "subsystem == 'local.macdm.app'"))
            .compactMap { ($0 as? OSLogEntryLog)?.composedMessage }
        #expect(entries.contains { $0.contains("Listening on loopback port") })
        #expect(!entries.contains { $0.contains(marker) || $0.contains(h.token) })
    }

    // MARK: Endpoints

    @Test func pingNeedsNoTokenAndSaysNothingElse() async throws {
        let h = try await Harness()
        let reply = try #require(try await h.send(h.request("GET", "/v1/ping", token: .some(nil))))
        #expect(reply.status == 200)
        #expect(reply.json == .object(["app": .string("MacDM"), "api": .int(1)]))
        #expect(reply.headers["cache-control"] == "no-store")
        #expect(reply.headers["connection"] == "close")
        #expect(!reply.hasCORSHeaders)
    }

    @Test func statusAndCaptureSettings() async throws {
        let h = try await Harness()
        var settings = Settings()
        settings.captureExtensions = ["zip"]
        settings.captureMinimumSize = 42
        settings.captureBlockedSites = ["blocked.example"]
        await h.handler.set(settings: settings)

        let status = try #require(try await h.send(h.request("GET", "/v1/status", origin: "chrome-extension://abc")))
        #expect(status.json?["running"] == .int(3) && status.json?["queued"] == .int(5))
        #expect(status.json?["bytesPerSecond"] == .int(8_300_000))
        #expect(status.json?["version"]?.stringValue?.isEmpty == false)
        // Without this the extension could send but not read the answer.
        #expect(status.headers["access-control-allow-origin"] == "chrome-extension://abc")

        let capture = try #require(try await h.send(h.request("GET", "/v1/settings/capture")))
        #expect(capture.json == .object([
            "captureExtensions": .array([.string("zip")]), "captureMinimumSize": .int(42),
            "captureAllowedSites": .array([]), "captureBlockedSites": .array([.string("blocked.example")]),
        ]))
    }

    @Test func activeJobsAreCappedAtTwenty() async throws {
        let h = try await Harness()
        await h.handler.set(jobs: (0..<30).map {
            CaptureJob(id: UUID(), name: "f\($0)", fraction: $0 == 0 ? .nan : 0.5, bytesPerSecond: .infinity, status: .running)
        })
        let reply = try #require(try await h.send(h.request("GET", "/v1/jobs?state=active")))
        #expect(reply.status == 200)
        let rows = try #require(reply.json?["jobs"]?.arrayValue)
        #expect(rows.count == 20)
        #expect(rows[0]["fraction"] == nil && rows[1]["fraction"] == .double(0.5))
        #expect(rows[0]["status"] == .string("running") && rows[0]["bytesPerSecond"] == .int(0))
        #expect(try await h.send(h.request("GET", "/v1/jobs"))?.status == 400)
    }

    @Test func pauseAndResume() async throws {
        let h = try await Harness()
        let known = h.handler.known, unknown = UUID()
        #expect(try await h.send(h.request("POST", "/v1/jobs/\(known)/pause"))?.status == 200)
        #expect(try await h.send(h.request("POST", "/v1/jobs/\(known)/resume"))?.status == 200)
        #expect(try await h.send(h.request("POST", "/v1/jobs/\(unknown)/pause"))?.status == 404)
        #expect(try await h.send(h.request("GET", "/v1/jobs/\(known)/pause"))?.status == 405)
        #expect(try await h.send(h.request("POST", "/v1/jobs/\(known)/delete"))?.status == 404)
        #expect(await h.handler.paused == [known, unknown])
        #expect(await h.handler.resumed == [known])
    }

    @Test func confirmShowsTheSheetInsteadOfAdding() async throws {
        let h = try await Harness()
        let reply = try #require(try await h.post(simpleJob, extra: #","confirm":true"#))
        #expect(reply.status == 201)
        #expect(reply.json?["ids"]?.arrayValue?.isEmpty == true)
        #expect(await h.handler.confirmed.count == 1)
        #expect(await h.handler.submitted.isEmpty)
    }

    @Test func outcomesAreReported() async throws {
        let h = try await Harness()
        let added = UUID(), twin = UUID(), done = UUID()
        let refusal = AddOutcome.rejected(JobError(code: "x", message: "x"))
        await h.handler.set(outcomes: [.added(added), .duplicate(existing: twin), refusal, .duplicateCompleted(existing: done)])
        let reply = try #require(try await h.post(simpleJob))
        #expect(reply.status == 201)
        #expect(reply.json?["ids"] == .array([.string(added.uuidString)]))
        #expect(reply.json?["duplicates"] == .array([.string(twin.uuidString)]))
        #expect(reply.json?["completed"] == .array([.string(done.uuidString)]))
        #expect(reply.json?["rejected"] == .array([.int(2)]))
        // A 201 makes the extension cancel the browser's download, so taking nothing must not say it.
        await h.handler.set(outcomes: [refusal])
        #expect(try await h.post(simpleJob)?.status == 503)
    }

    // MARK: Taking a request back

    private func withdraw(_ h: Harness, _ id: UUID) async throws -> Bool? {
        let reply = try await h.send(h.request("POST", "/v1/requests/\(id.uuidString)/withdraw", body: "{}"))
        #expect(reply?.status == 200)
        return reply?.json?["kept"]?.boolValue
    }

    @Test(arguments: [true, false]) func aWithdrawnRequestEndsWithOneOwner(kept: Bool) async throws {
        let h = try await Harness(), id = UUID(), job = UUID()
        await h.handler.set(outcomes: [.added(job)])
        await h.handler.set(keeps: kept)
        #expect(try await h.post(simpleJob, extra: #","request":"\#(id.uuidString)""#)?.status == 201)
        #expect(try await withdraw(h, id) == kept)
        // Asking again changes nothing.
        #expect(try await withdraw(h, id) == kept)
        #expect(await h.handler.withdrawn == [job])
    }

    @Test func aRequestTakenBackBeforeItArrivesIsRefused() async throws {
        let h = try await Harness(), id = UUID()
        #expect(try await withdraw(h, id) == false)
        #expect(try await h.post(simpleJob, extra: #","request":"\#(id.uuidString)""#)?.status == 409)
        #expect(await h.handler.submitted.isEmpty)
    }

    @Test func aRequestTakenBackWhileItIsWorkedOnWaitsForTheOutcome() async throws {
        let h = try await Harness(), id = UUID(), job = UUID()
        await h.handler.set(outcomes: [.added(job)])
        await h.handler.holdSubmission()
        async let answer = h.post(simpleJob, extra: #","request":"\#(id.uuidString)""#)
        #expect(await eventually { await h.handler.isHolding })
        async let kept = withdraw(h, id)
        try await Task.sleep(for: .milliseconds(100))
        #expect(await h.handler.withdrawn.isEmpty)
        await h.handler.release()
        #expect(try await kept == false)
        _ = try await answer
        #expect(await h.handler.withdrawn == [job])
    }

    @Test func theSameRequestTwiceAddsOnce() async throws {
        let h = try await Harness(), extra = #","request":"\#(UUID().uuidString)""#
        let first = try #require(try await h.post(simpleJob, extra: extra))
        let second = try #require(try await h.post(simpleJob, extra: extra))
        #expect(first.json == second.json)
        #expect(await h.handler.submitted.count == 1)
    }

    @Test func whatWasAlreadyComingStaysAndWhatWasFinishedDoesNot() async throws {
        let h = try await Harness(), twin = UUID(), done = UUID()
        await h.handler.set(outcomes: [.duplicate(existing: UUID())])
        _ = try await h.post(simpleJob, extra: #","request":"\#(twin.uuidString)""#)
        #expect(try await withdraw(h, twin) == true)
        await h.handler.set(outcomes: [.duplicateCompleted(existing: UUID())])
        _ = try await h.post(simpleJob, extra: #","request":"\#(done.uuidString)""#)
        #expect(try await withdraw(h, done) == false)
        #expect(await h.handler.withdrawn.isEmpty)
    }

    @Test func requestIdsAreCheckedAndForgottenInOrder() async throws {
        let h = try await Harness()
        #expect(try await h.post(simpleJob, extra: #","request":"1""#)?.status == 400)
        #expect(try await h.send(h.request("POST", "/v1/requests/1/withdraw", body: "{}"))?.status == 404)
        #expect(try await h.send(h.request("GET", "/v1/requests/\(UUID().uuidString)/withdraw"))?.status == 405)
        #expect(try await h.send(h.request("POST", "/v1/requests/\(UUID().uuidString)/withdraw", token: .some(nil),
                                           body: "{}"))?.status == 401)
    }

    // MARK: The browser's name

    @Test func theBrowserHeaderCountsOnlyWithTheToken() async throws {
        let h = try await Harness()
        let header = ["X-MacDM-Browser: Brave"]
        #expect(try await h.send(h.request("GET", "/v1/ping", token: .some(nil), headers: header))?.status == 200)
        #expect(try await h.send(h.request("GET", "/v1/status", token: .some(nil), headers: header))?.status == 401)
        #expect(await h.server.lastSeen().isEmpty)
        #expect(try await h.send(h.request("GET", "/v1/status", headers: header))?.status == 200)
        #expect(Array(await h.server.lastSeen().keys) == ["Brave"])
        // Only shown, so it is cut to size; sent twice it is refused like every header that counts.
        let long = ["X-MacDM-Browser: " + String(repeating: "x", count: 500)]
        #expect(try await h.send(h.request("GET", "/v1/status", headers: long))?.status == 200)
        #expect(await h.server.lastSeen().keys.map(\.count).max() == JobsPayload.maximumBrowserName)
        #expect(try await h.send(h.request("GET", "/v1/status", headers: header + header)) == nil)
    }

    @Test func aPreflightAllowsTheBrowserHeader() async throws {
        let h = try await Harness()
        let origin = "chrome-extension://" + String(repeating: "a", count: 32)
        let reply = try #require(try await h.send(h.request(
            "OPTIONS", "/v1/status", token: .some(nil), origin: origin,
            headers: ["Access-Control-Request-Method: GET", "Access-Control-Request-Headers: x-macdm-browser"])))
        #expect(reply.status == 204)
        #expect(reply.headers["access-control-allow-headers"]?.contains("X-MacDM-Browser") == true)
    }

    // MARK: Listener

    @Test func saysWhetherItIsListening() async throws {
        let h = try await Harness()
        #expect(await h.server.listeningPort() == h.port)
        var failures = await h.server.listenerFailures().makeAsyncIterator()
        await h.server.listenerFailed(port: h.port)
        #expect(await h.server.listeningPort() == nil)
        #expect(await failures.next() == h.port)
        #expect(try await h.server.start(port: 0) > 0)
        await h.server.stop()
        #expect(await h.server.listeningPort() == nil)
    }

    @Test func listensOnBothLoopbackAddresses() async throws {
        let h = try await Harness()
        let request = h.request("GET", "/v1/ping", host: "[::1]:\(h.port)"), port = h.port
        let reply = try await blocking { try RawSocket(address: "::1", port: port).exchange(request) }
        #expect(reply?.status == 200)
    }

    @Test func busyPortKeepsTheWorkingListener() async throws {
        let h = try await Harness(), other = try await Harness()
        await #expect(throws: CaptureServerError.portInUse(other.port)) { try await h.server.start(port: other.port) }
        #expect(try await h.send(h.request("GET", "/v1/ping"))?.status == 200)
        await #expect(throws: CaptureServerError.self) { try await h.server.start(port: 70000) }
        await #expect(throws: CaptureServerError.self) { try await h.server.start(port: -1) }
        #expect(try await h.send(h.request("GET", "/v1/ping"))?.status == 200)
    }

    /// Someone waiting on `::1` alone would receive the token of an extension that uses `localhost`.
    @Test func portTakenOnIPv6OnlyCountsAsBusy() async throws {
        let squatter = try Squatter(), h = try await Harness()
        await #expect(throws: CaptureServerError.portInUse(squatter.port)) {
            try await h.server.start(port: squatter.port)
        }
        #expect(try await h.send(h.request("GET", "/v1/ping"))?.status == 200)
    }

    @Test func portChangeMovesTheServer() async throws {
        let h = try await Harness()
        let old = h.port
        #expect(try await h.server.start(port: old) == old)
        let new = try await h.server.start(port: 0)
        #expect(new != old)
        await #expect(throws: POSIXError(.ECONNREFUSED)) { try await blocking { _ = try RawSocket(port: old) } }
        // The Host list follows the port.
        let request = h.request("GET", "/v1/status", host: "127.0.0.1:\(new)")
        #expect(try await blocking { try RawSocket(port: new).exchange(request) }?.status == 200)
        let stale = h.request("GET", "/v1/status")
        #expect(try await blocking { try RawSocket(port: new).exchange(stale) }?.status == 403)
    }

    @Test func stopClosesAndTheSamePortCanBeOpenedAgain() async throws {
        let h = try await Harness()
        for _ in 0..<5 {
            #expect(try await h.send(h.request("GET", "/v1/ping"))?.status == 200)
            await h.server.stop()
            let port = h.port
            await #expect(throws: POSIXError(.ECONNREFUSED)) { try await blocking { _ = try RawSocket(port: port) } }
            #expect(try await h.server.start(port: port) == port)
        }
        async let a = h.server.start(port: 0)
        async let b: Void = h.server.stop()
        async let c = h.server.start(port: h.port)
        _ = try await (a, b, c)
        await h.server.stop()
    }

    @Test func droppedServerClosesItsPort() async throws {
        let directory = try TemporaryDirectory()
        var server: CaptureServer? = CaptureServer(paths: directory.paths, handler: FakeHandler())
        weak let watched = server
        let port = try #require(try await server?.start(port: 0))
        server = nil
        #expect(await eventually { watched == nil })
        #expect(await eventually { (try? await blocking { _ = try RawSocket(port: port) }) == nil })
    }

    // MARK: Token file

    @Test func tokenFileIsPrivateAndSurvivesARestart() async throws {
        let h = try await Harness()
        let file = h.directory.paths.captureTokenFile
        #expect(h.token.utf8.count == 43)
        #expect(try permissions(file) == 0o600)
        #expect(chmod(file.path(percentEncoded: false), 0o644) == 0)
        let again = CaptureServer(paths: h.directory.paths, handler: h.handler)
        #expect(try await again.token() == h.token)
        #expect(try permissions(file) == 0o600)
    }

    @Test(arguments: ["", "short", String(repeating: "!", count: 43), String(repeating: "A", count: 44)])
    func damagedTokenFileIsReplaced(content: String) async throws {
        let directory = try TemporaryDirectory(), file = directory.paths.captureTokenFile
        try FileManager.default.createDirectory(at: directory.paths.dataDirectory, withIntermediateDirectories: true)
        try Data(content.utf8).write(to: file)
        let token = try await CaptureServer(paths: directory.paths, handler: FakeHandler()).token()
        #expect(token.utf8.count == 43 && token != content)
        #expect(try permissions(file) == 0o600)
    }

    @Test func symbolicLinkInPlaceOfTheTokenIsNotFollowed() async throws {
        let directory = try TemporaryDirectory(), file = directory.paths.captureTokenFile
        let target = directory.url.appending(path: "planted")
        try FileManager.default.createDirectory(at: directory.paths.dataDirectory, withIntermediateDirectories: true)
        let planted = String(repeating: "P", count: 43)
        try Data(planted.utf8).write(to: target)
        try FileManager.default.createSymbolicLink(at: file, withDestinationURL: target)
        #expect(try await CaptureServer(paths: directory.paths, handler: FakeHandler()).token() != planted)
        #expect(try String(contentsOf: target, encoding: .utf8) == planted)
    }

    @Test func withoutATokenThePortStaysClosed() async throws {
        let directory = try TemporaryDirectory()
        // A file where the data directory should be.
        try Data().write(to: directory.paths.dataDirectory)
        let server = CaptureServer(paths: directory.paths, handler: FakeHandler())
        await #expect(throws: CaptureServerError.tokenUnavailable) { try await server.start(port: 0) }
    }

    @Test func tokenDoesNotPrintItself() throws {
        let directory = try TemporaryDirectory()
        let token = try CaptureToken.create(at: directory.paths.captureTokenFile)
        var dumped = ""
        dump(token, to: &dumped)
        #expect(!"\(token) \(String(reflecting: token)) \(dumped)".contains(token.value))
        #expect(token.matches(token.value))
        #expect(!token.matches(String(token.value.dropLast())) && !token.matches("") && !token.matches(token.value + "A"))
    }

    // MARK: Helpers

    private func permissions(_ file: URL) throws -> Int {
        let attributes = try FileManager.default.attributesOfItem(atPath: file.path(percentEncoded: false))
        return try #require(attributes[.posixPermissions] as? Int)
    }

    /// The first IPv4 address of an interface that is up and is not loopback.
    private static func lanAddress() -> String? {
        var list: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&list) == 0 else { return nil }
        defer { freeifaddrs(list) }
        var next = list
        while let entry = next?.pointee {
            next = entry.ifa_next
            let flags = Int32(bitPattern: entry.ifa_flags)
            guard flags & IFF_UP != 0, flags & (IFF_LOOPBACK | IFF_POINTOPOINT) == 0, let address = entry.ifa_addr,
                  address.pointee.sa_family == sa_family_t(AF_INET) else { continue }
            var text = [CChar](repeating: 0, count: Int(NI_MAXHOST))
            guard getnameinfo(address, socklen_t(address.pointee.sa_len), &text, socklen_t(text.count), nil, 0,
                              NI_NUMERICHOST) == 0 else { continue }
            return String(decoding: text.prefix { $0 != 0 }.map(UInt8.init(bitPattern:)), as: UTF8.self)
        }
        return nil
    }
}

/// Hands a socket from one blocking step to the next; only one uses it at a time.
struct Boxed<T>: @unchecked Sendable {
    let value: T
    init(_ value: T) { self.value = value }
}

/// Holds a port on `::1` only.
private final class Squatter {
    let port: Int
    private let descriptor: Int32

    init() throws {
        descriptor = socket(AF_INET6, SOCK_STREAM, 0)
        var address = sockaddr_in6()
        address.sin6_family = sa_family_t(AF_INET6)
        address.sin6_addr = in6addr_loopback
        var size = socklen_t(MemoryLayout<sockaddr_in6>.size)
        let descriptor = descriptor
        let bound = withUnsafeMutablePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                bind(descriptor, $0, size) == 0 && listen(descriptor, 1) == 0 && getsockname(descriptor, $0, &size) == 0
            }
        }
        port = Int(in_port_t(bigEndian: address.sin6_port))
        try #require(bound)
    }

    deinit { close(descriptor) }
}

/// Does with a draft what the queue does, using the real stores.
private actor StoringHandler: CaptureHandling {
    let store: FileJobStore
    let secrets: FileSecretStore
    private(set) var ids: [Job.ID] = []

    init(paths: AppPaths) {
        store = FileJobStore(paths: paths)
        secrets = FileSecretStore(paths: paths)
    }

    func submit(_ drafts: [JobDraft]) async -> [AddOutcome] {
        var outcomes: [AddOutcome] = []
        for draft in drafts {
            let job = Job(name: draft.name ?? "f.zip", sources: [Source(url: draft.url)], destinationDirectory: "/tmp",
                          request: draft.request, origin: draft.origin)
            guard (try? secrets.setJobSecrets(draft.secrets, for: job.id)) != nil else { return [] }
            await store.upsert(job)
            ids.append(job.id)
            outcomes.append(.added(job.id))
        }
        return outcomes
    }
    func confirm(_ drafts: [JobDraft]) async {}
    func captureStatus() async -> CaptureStatus { CaptureStatus(running: 0, queued: 0, bytesPerSecond: 0) }
    func activeJobs(limit: Int) async -> [CaptureJob] { [] }
    func pauseJob(_ id: Job.ID) async -> Bool { false }
    func resumeJob(_ id: Job.ID) async -> Bool { false }
    func captureSettings() async -> Settings { Settings() }
}
