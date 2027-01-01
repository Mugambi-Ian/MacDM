import Foundation
@testable import MacDMEngine
import MacDMModels
import MacDMTestSupport
import Testing

@Suite struct SegmentTests {
    /// Also checks what the invariants alone do not: no byte is ever written twice or skipped.
    @Test func E19_invariantsFuzz() throws {
        var random = SystemRandomNumberGenerator()
        for _ in 0..<5 {
            let page: Int64 = 4096
            let total = Int64.random(in: 2000...20_000, using: &random) * page + Int64.random(in: 0..<page, using: &random)
            var map = SegmentMap.plan(total: total, isRanged: true, connections: .random(in: 1...32, using: &random))
            var written = [Bool](repeating: false, count: Int(total / page) + 1)
            var owned: [Int: Int] = [:]
            var pending: [Int: (offset: Int64, count: Int)] = [:]
            let minSplit = [Int64(65536), 262_144, MiB].randomElement(using: &random)!

            for step in 0..<10_000 {
                let connection = Int.random(in: 0..<32, using: &random)
                switch Int.random(in: 0..<10, using: &random) {
                case 0...2:
                    guard owned[connection] == nil else { break }
                    let expected = map.hasWork(minSplit: minSplit)
                    let entry = map.claim(for: connection, source: connection % 3, minSplit: minSplit)
                    #expect((entry != nil) == expected)
                    owned[connection] = entry?.id
                case 3...8:
                    guard let id = owned[connection] else { break }
                    if let write = pending.removeValue(forKey: connection) {
                        // Sometimes the disk takes only part of it.
                        let done = Bool.random(using: &random) ? write.count : Int.random(in: 0...(write.count / Int(page)), using: &random) * Int(page)
                        for index in Int(write.offset / page)..<Int((write.offset + Int64(done) + page - 1) / page) {
                            #expect(!written[index])
                            written[index] = true
                        }
                        if map.endWrite(id, by: connection, count: done) {
                            map.release(id, by: connection)
                            owned[connection] = nil
                        }
                    } else {
                        let place = map.beginWrite(id, by: connection, count: Int.random(in: 1...64, using: &random) * Int(page))
                        let write = try #require(place)
                        #expect(write.count > 0)
                        for other in pending.values {
                            #expect(write.offset + Int64(write.count) <= other.offset || other.offset + Int64(other.count) <= write.offset)
                        }
                        pending[connection] = write
                    }
                default:
                    guard pending[connection] == nil, let id = owned.removeValue(forKey: connection) else { break }
                    map.release(id, by: connection)
                }
                try Segment.validate(map.entries.map(\.segment), total: total)
                if step % 100 == 0 {
                    let snapshot = map.snapshot
                    try Segment.validate(snapshot, total: total)
                    #expect(snapshot.reduce(0) { $0 + $1.received } == map.received)
                }
                if map.isComplete { break }
            }
            if map.isComplete {
                let pages = written.dropLast(total % page == 0 ? 1 : 0)
                #expect(!pages.contains(false))
            }
        }
    }

    @Test func initialPlan() {
        #expect(SegmentMap.plan(total: 2 * MiB - 1, isRanged: true, connections: 8).entries.count == 1)
        #expect(SegmentMap.plan(total: 3 * MiB, isRanged: true, connections: 8).entries.count == 3)
        #expect(SegmentMap.plan(total: 100 * MiB + 5, isRanged: true, connections: 8).entries.map(\.segment.start).allSatisfy { $0 % 65536 == 0 })
        #expect(SegmentMap.plan(total: 100 * MiB, isRanged: false, connections: 8).entries.count == 1)
        #expect(SegmentMap.plan(total: nil, isRanged: false, connections: 8).entries.map(\.segment) == [Segment(start: 0, end: .max)])
    }

    @Test func streamIsNeverSplit() {
        var map = SegmentMap.plan(total: 100 * MiB, isRanged: false, connections: 8)
        let first = map.claim(for: 1, source: 0, minSplit: MiB)
        #expect(first != nil)
        #expect(!map.hasWork(minSplit: MiB))
        let second = map.claim(for: 2, source: 0, minSplit: MiB)
        #expect(second == nil)
    }

    /// The part being written stays with its connection.
    @Test func splitAvoidsWriteInProgress() throws {
        var map = SegmentMap(segments: [Segment(start: 0, end: 8 * MiB)], total: 8 * MiB)
        let first = map.claim(for: 1, source: 0, minSplit: MiB)
        let entry = try #require(first)
        _ = map.beginWrite(entry.id, by: 1, count: Int(5 * MiB))
        let second = map.claim(for: 2, source: 0, minSplit: MiB)
        let new = try #require(second)
        #expect(new.segment.start >= 5 * MiB)
        map.endWrite(entry.id, by: 1, count: Int(5 * MiB))
        #expect(map.received == 5 * MiB)
    }
}

@Suite struct HTTPTests {
    @Test func contentRange() {
        #expect(ContentRange("bytes 0-0/123").map { ($0.bounds, $0.total) }! == (0...0, 123))
        #expect(ContentRange("bytes 5-9/*")?.total == nil)
        #expect(ContentRange("bytes 5-9/*")?.bounds == 5...9)
        #expect(ContentRange("bytes */0")?.total == 0)
        for bad in ["", "bytes", "bytes 9-5/10", "bytes 0-10/10", "bytes -1-5/10", "bytes 0-9223372036854775807/*", "bytes 0-1/99999999999999999999",
                    "items 0-1/2", "bytes 0-1", "bytes a-b/c", "bytes 0-1/2/3", "bytes +1-2/3", "bytes 0-1/"] {
            #expect(ContentRange(bad) == nil, "\(bad)")
        }
    }

    @Test func parsersSurviveRandomText() {
        let alphabet = Array("bytes 0123456789-/*%'\";=\\filename*UTF-8, é\u{0}")
        for _ in 0..<5000 {
            let text = String((0..<Int.random(in: 0...60)).map { _ in alphabet.randomElement()! })
            _ = ContentRange(text)
            _ = ContentRange("bytes " + text)
            _ = ResponseName.fileName(fromDisposition: "attachment;" + text)
            _ = ResponseName.fileName(fromDisposition: "attachment; filename*=UTF-8''" + text)
            _ = RetryAfter.parse(text)
        }
    }

    @Test func disposition() {
        func name(_ header: String) -> String? { ResponseName.fileName(fromDisposition: header) }
        #expect(name("attachment; filename=\"a b.zip\"") == "a b.zip")
        #expect(name("attachment; filename=plain.zip; size=3") == "plain.zip")
        #expect(name("attachment; filename=\"q\\\"uote;.zip\"") == "q\"uote;.zip")
        #expect(name("attachment; filename=\"x.zip\"; filename*=UTF-8''na%C3%AFve%20file.zip") == "naïve file.zip")
        #expect(name("attachment; filename*=ISO-8859-1'en'%A3.txt") == "£.txt")
        #expect(name("attachment; filename*=UTF-8''bad%ZZ; filename=ok.txt") == "ok.txt")
        #expect(name("inline") == nil)
    }

    @Test func nameFallsBack() {
        func name(_ final: String, _ original: String = "https://a.test/", type: String? = nil) -> String {
            ResponseName.derive(disposition: nil, contentType: type, finalURL: URL(string: final)!, originalURL: URL(string: original)!)
        }
        #expect(name("https://a.test/x%20y.zip?q=1") == "x y.zip")
        #expect(name("https://a.test/", "https://a.test/orig.bin") == "orig.bin")
        #expect(name("https://a.test/") == "download")
        #expect(name("https://a.test/file", type: "application/pdf; charset=x") == "file.pdf")
        #expect(name("https://a.test/..%2F..%2Fetc") == "-..-etc")
    }

    @Test func retryAfter() {
        #expect(RetryAfter.parse("5") == .seconds(5))
        #expect(RetryAfter.parse("99999999999999999999999") == .seconds(120))
        #expect(RetryAfter.parse("Thu, 01 Jan 2026 00:00:10 GMT", now: Date(timeIntervalSince1970: 1_767_225_600)) == .seconds(10))
        #expect(RetryAfter.parse("Thu, 01 Jan 2020 00:00:10 GMT") == .zero)
        #expect(RetryAfter.parse("soon") == nil)
    }

    // MARK: Section 4.4

    private func outcome(_ status: Int, _ headers: [String: String], etag: String? = "\"a\"", ranged: Bool = true) -> FetchOutcome? {
        let plan = FetchPlan(entry: 0, sourceIndex: 0, url: URL(string: "http://127.0.0.1/f")!, range: ranged ? 100..<200 : nil, total: 1000,
                             validators: Validators(etag: etag, lastModified: "then"), isPrimary: true)
        let response = HTTPURLResponse(url: plan.url, statusCode: status, httpVersion: "HTTP/1.1", headerFields: headers)!
        if case .failure(let refusal) = Connection.validate(response, for: plan) { return refusal.outcome }
        return nil
    }

    @Test func responseValidation() {
        func isChanged(_ outcome: FetchOutcome?) -> Bool { if case .resourceChanged = outcome { true } else { false } }
        func isViolation(_ outcome: FetchOutcome?) -> Bool { if case .protocolViolation = outcome { true } else { false } }
        let good = ["Content-Range": "bytes 100-199/1000", "Content-Length": "100", "ETag": "\"a\""]
        func with(_ changes: [String: String]) -> [String: String] { good.merging(changes) { $1 } }

        #expect(outcome(206, good) == nil)
        #expect(outcome(206, with(["Content-Range": "bytes 100-149/1000", "Content-Length": "50"])) == nil)
        #expect(outcome(206, with(["Content-Encoding": "identity"])) == nil)
        #expect(isChanged(outcome(200, [:])))
        #expect(isChanged(outcome(206, with(["Content-Range": "bytes 100-199/1001"]))))
        #expect(isChanged(outcome(206, with(["ETag": "\"b\""]))))
        #expect(isChanged(outcome(206, with(["ETag": "W/\"b\"", "Last-Modified": "now"]))))
        #expect(isChanged(outcome(416, ["Content-Range": "bytes */50"])))
        #expect(isViolation(outcome(206, with(["Content-Range": "bytes 101-199/1000"]))))
        #expect(isViolation(outcome(206, with(["Content-Range": "bytes 100-199/*"]))))
        #expect(isViolation(outcome(206, with(["Content-Length": "99"]))))
        #expect(isViolation(outcome(206, with(["Content-Encoding": "gzip"]))))
        #expect(isViolation(outcome(206, ["Content-Type": "multipart/byteranges"])))
        #expect(isViolation(outcome(206, good, ranged: false)))
        #expect(outcome(200, ["Content-Length": "1000"], ranged: false) == nil)
        #expect(isChanged(outcome(200, ["Content-Length": "999"], ranged: false)))
        if case .http(429, .seconds(7)) = outcome(429, ["Retry-After": "7"]) {} else { Issue.record("429") }
    }

    // MARK: Section 10

    private func factory(cookie: String? = nil, authorization: String? = nil, context: RequestContext = RequestContext(),
                         origin: String = "https://files.example.test/a") -> RequestFactory {
        let origin = URL(string: origin)!
        return RequestFactory(jar: CookieJar(seed: cookie, origin: origin),
                              credentials: authorization.map { [.init(origin: origin, authorization: $0)] } ?? [], context: context, userAgent: "UA", origins: [origin])
    }

    @Test func secretsStayWithTheirHost() {
        let factory = factory(cookie: "a=1; b=x=y", authorization: "Basic Zm9v")
        func sent(_ url: String) -> [String: String] { factory.request(URL(string: url)!, range: nil, ifRange: nil).allHTTPHeaderFields ?? [:] }
        #expect(sent("https://files.example.test/other")["Cookie"] == "a=1; b=x=y")
        #expect(sent("https://files.example.test/other")["Authorization"] == "Basic Zm9v")
        for url in ["https://cdn.example.test/x", "https://example.test/x", "http://files.example.test/x", "https://evilfiles.example.test/"] {
            #expect(sent(url)["Cookie"] == nil, "\(url)")
            #expect(sent(url)["Authorization"] == nil, "\(url)")
        }
        #expect(sent("https://files.example.test:8443/x")["Authorization"] == nil)
    }

    @Test func setCookieGoesBackToItsSetterOnly() {
        let factory = factory(cookie: "a=1")
        func receive(_ header: String, from url: String) {
            let url = URL(string: url)!
            factory.jar.store(HTTPURLResponse(url: url, statusCode: 302, httpVersion: nil, headerFields: ["Set-Cookie": header])!, from: url)
        }
        receive("t=2; Path=/", from: "https://cdn.example.test/x")
        receive("evil=1; Domain=other.test", from: "https://cdn.example.test/x")
        receive("a=9", from: "https://files.example.test/a")
        #expect(factory.jar.header(for: URL(string: "https://cdn.example.test/y")!) == "t=2")
        #expect(factory.jar.header(for: URL(string: "https://files.example.test/y")!) == "a=9")
        #expect(factory.jar.header(for: URL(string: "https://third.example.test/y")!) == nil)
    }

    @Test func customHeaders() {
        let context = RequestContext(referer: URL(string: "https://u:p@site.test/page")!, headers: [
            HTTPHeader(name: "User-Agent", value: "Mine"), HTTPHeader(name: "Range", value: "bytes=5-"), HTTPHeader(name: "Host", value: "x"),
            HTTPHeader(name: "Accept-Encoding", value: "gzip"), HTTPHeader(name: "X-A", value: "1"), HTTPHeader(name: "X-B", value: "1\r\nX-C: 2"),
        ])
        let request = factory(context: context).request(URL(string: "https://files.example.test/a")!, range: 10..<20, ifRange: "\"e\"")
        #expect(request.value(forHTTPHeaderField: "User-Agent") == "Mine")
        #expect(request.value(forHTTPHeaderField: "Referer") == "https://site.test/page")
        #expect(request.value(forHTTPHeaderField: "Range") == "bytes=10-19")
        #expect(request.value(forHTTPHeaderField: "If-Range") == "\"e\"")
        #expect(request.value(forHTTPHeaderField: "Accept-Encoding") == "identity")
        #expect(request.value(forHTTPHeaderField: "X-A") == "1")
        #expect(request.value(forHTTPHeaderField: "X-B") == nil)
        #expect(request.value(forHTTPHeaderField: "Host") == nil)

        for elsewhere in ["https://cdn.example.test/a", "http://files.example.test/a", "https://files.example.test:8443/a"] {
            let request = factory(context: context).request(URL(string: elsewhere)!, range: nil, ifRange: nil)
            #expect(request.value(forHTTPHeaderField: "User-Agent") == "UA")
            #expect(request.value(forHTTPHeaderField: "Referer") == "https://site.test/")
            #expect(request.value(forHTTPHeaderField: "X-A") == nil)
        }
    }

    @Test func weakTagIsNotUsedForIfRange() {
        #expect(Validators(etag: "W/\"a\"", lastModified: "then").ifRange == "then")
        #expect(Validators(etag: "\"a\"", lastModified: "then").ifRange == "\"a\"")
        #expect(Validators(etag: "W/\"a\"").ifRange == nil)
    }

    @Test func proxyPasswordGoesOnlyWhereTheProxyAskedForIt() throws {
        let login = ProxyLogin(user: "me", password: "pw", bypass: ["internal.test", "*.local", ".corp.test", "10.0.0.0/8", "192.168"])
        func url(_ text: String) -> URL { URL(string: text)! }
        func reply(_ text: String, _ status: Int) -> HTTPURLResponse {
            HTTPURLResponse(url: url(text), statusCode: status, httpVersion: nil, headerFields: nil)!
        }
        #expect(login.header(for: url("http://files.test/a")) == nil)
        #expect(!login.isWorthAnotherTry(after: reply("http://files.test/a", 401)))
        #expect(login.isWorthAnotherTry(after: reply("http://files.test/a", 407)))
        #expect(!login.isWorthAnotherTry(after: reply("http://files.test/b", 407)))
        #expect(login.header(for: url("http://files.test/b")) == JobSecrets.basic(user: "me", password: "pw"))
        for other in ["https://files.test/b", "http://files.test:81/b", "http://other.test/"] {
            #expect(login.header(for: url(other)) == nil, "\(other)")
        }
        for direct in ["http://internal.test/", "http://a.internal.test/", "http://x.local/", "http://a.corp.test/", "http://10.1.2.3/",
                       "http://192.168.1.1/", "http://127.0.0.1/", "http://localhost/", "http://[::1]/", "https://files.test/"] {
            #expect(!login.isWorthAnotherTry(after: reply(direct, 407)), "\(direct)")
            #expect(login.header(for: url(direct)) == nil, "\(direct)")
        }
        let request = RequestFactory(jar: CookieJar(seed: nil, origin: url("http://files.test")), credentials: [], context: RequestContext(),
                                     userAgent: "x", proxyLogin: login).request(url("http://files.test/b"), range: nil, ifRange: nil)
        #expect(request.value(forHTTPHeaderField: "Proxy-Authorization") != nil)
    }

    @Test func proxySettings() {
        var settings = EngineSettings()
        func maker() -> SessionMaker { SessionMaker(factory: .live, settings: settings, proxyPassword: nil) }
        #expect(maker().proxyDictionary() == nil)
        settings.proxy = "http://user@127.0.0.1:8080"
        settings.proxyBypass = ["internal.test"]
        #expect(maker().proxyDictionary()?["HTTPSProxy"] as? String == "127.0.0.1")
        #expect(maker().proxyDictionary()?["HTTPPort"] as? Int == 8080)
        #expect(maker().proxyDictionary()?["ExceptionsList"] as? [String] == ["internal.test"])
        settings.proxy = "socks5://127.0.0.1"
        #expect(maker().proxyDictionary()?["SOCKSPort"] as? Int == 1080)
        settings.proxy = "nonsense"
        #expect(maker().proxyDictionary() == nil)
    }
}

@Suite struct LimiterTests {
    @Test func debtIsRepaidAtTheRate() async throws {
        let clock = ManualClock()
        let elapsed = EngineClock(clock).elapsed
        let bucket = TokenBucket(rate: 1_000_000, now: elapsed)
        let first = try #require(bucket.charge(1_000_000))
        #expect(abs(bucket.delay(for: first).seconds - 1) < 0.001)
        let second = try #require(bucket.charge(500_000))
        #expect(abs(bucket.delay(for: second).seconds - 1.5) < 0.001)
        await clock.advance(by: .seconds(1))
        #expect(bucket.delay(for: first) == .zero)
        #expect(abs(bucket.delay(for: second).seconds - 0.5) < 0.001)
    }

    @Test func idleTimeEarnsAtMostTheBurst() async throws {
        let clock = ManualClock()
        let bucket = TokenBucket(rate: 1_000_000, now: EngineClock(clock).elapsed)
        await clock.advance(by: .seconds(60))
        #expect(bucket.delay(for: try #require(bucket.charge(250_000))) == .zero)
        #expect(abs(bucket.delay(for: try #require(bucket.charge(100_000))).seconds - 0.1) < 0.001)
    }

    @Test func changeOfRateAppliesToDebt() throws {
        let bucket = TokenBucket(rate: 1000, now: EngineClock(ManualClock()).elapsed)
        let ticket = try #require(bucket.charge(1_000_000))
        #expect(bucket.delay(for: ticket) > .seconds(900))
        bucket.setRate(1_000_000)
        #expect(bucket.delay(for: ticket) <= .seconds(1))
        bucket.setRate(nil)
        #expect(bucket.delay(for: ticket) == .zero)
        #expect(bucket.charge(5) == nil)
    }
}

@Suite struct ControllerTests {
    /// Runs time in steps of 250 ms. `speed` tells the throughput for a number of connections, and
    /// the connections asked for are there at the next step.
    private struct Simulation {
        var controller: AdaptiveController
        var now: Duration = .zero
        var ceiling = ConnectionPolicy.maximumConnections
        var isLimited = false
        /// Part of the speed that comes and goes from one step to the next.
        var noise = 0.0
        var random = SystemRandomNumberGenerator()
        /// Every count the controller asked for, in order.
        var targets: [Int] = []

        init(_ policy: ConnectionPolicy = .default, start: Int = 8, isRemembered: Bool = false) {
            controller = AdaptiveController(policy: policy, start: start, isRemembered: isRemembered, now: .zero)
        }

        var target: Int { controller.target }

        mutating func run(_ seconds: Int, _ speed: (Int) -> Double) {
            for _ in 0..<(seconds * 4) {
                now += .milliseconds(250)
                let open = controller.target
                let factor = 1 + Double.random(in: -noise...noise, using: &random)
                controller.sample(bytes: Int64(speed(open) * factor / 4), limited: isLimited, open: open, ceiling: ceiling, now: now)
                if controller.target != open { targets.append(controller.target) }
            }
        }
    }

    /// Each connection brings the same, up to what the line carries.
    private static func line(of connections: Int, each: Double = 250_000) -> (Int) -> Double { { Double(min($0, connections)) * each } }

    @Test func aServerThatPaysForEveryConnectionIsFollowedToTheCeiling() {
        var simulation = Simulation(.adaptive(max: 256))
        simulation.run(20) { Double($0) * 250_000 }
        // Half as many again at first; every step that brought what it promised doubles the next.
        #expect(simulation.targets == [12, 20, 36, 68, 132, 256])
        simulation.run(600) { Double($0) * 250_000 }
        #expect(simulation.target == 256)
        #expect(simulation.controller.best?.connections == 256)
    }

    @Test func theUsualCeilingIsThirtyTwo() {
        var simulation = Simulation()
        simulation.run(60) { Double($0) * 250_000 }
        #expect(simulation.targets == [12, 20, 32])
        #expect(simulation.controller.best?.connections == 32)
    }

    @Test func stepsOfFourBelowEight() {
        var simulation = Simulation(start: 2)
        simulation.run(5) { Double($0) * 1e6 }
        #expect(simulation.target == 6)
    }

    /// The line carries what 40 connections bring: more of them are tried once, in ever smaller
    /// steps, and not kept.
    @Test(arguments: [12, 40, 90, 150]) func theCountBeyondWhichNothingIsGainedIsFound(full: Int) {
        var simulation = Simulation(.adaptive(max: 256))
        simulation.run(120, Self.line(of: full))
        #expect(simulation.target >= full - AdaptiveController.smallestStep(above: full))
        #expect(simulation.target <= full + full / 4)
        #expect(simulation.targets.max()! <= max(2 * full, 16))
        // What it tries afterwards it gives back, and of what it has it keeps only what pays.
        let settled = simulation.target
        simulation.run(1800, Self.line(of: full))
        #expect(simulation.target <= settled)
        #expect(simulation.target >= full - AdaptiveController.smallestStep(above: full))
        #expect(simulation.target <= max(full + full / 8, 16))
    }

    @Test func nothingToGainStaysWhereItStarted() {
        var simulation = Simulation(.adaptive(max: 256))
        simulation.run(20) { _ in 1e7 }
        #expect(simulation.targets == [12, 10, 8])
        // One step is tried again after 60 s, 120 s, 240 s and then every 300 s.
        simulation.run(40) { _ in 1e7 }
        #expect(simulation.targets == [12, 10, 8])
        simulation.run(1200) { _ in 1e7 }
        #expect(simulation.targets.max() == 12)
        #expect(simulation.targets.count { $0 == 10 } == 6)
        #expect(simulation.target == 8)
    }

    /// A faster line is found at the next try, however long the download has been running.
    @Test func whatChangesLaterIsFollowed() {
        var simulation = Simulation(.adaptive(max: 256))
        simulation.run(3000, Self.line(of: 8))
        #expect(simulation.target == 8)
        simulation.run(400, Self.line(of: 200))
        #expect(simulation.target >= 175)
    }

    /// The line got slower, or other downloads took their part of it: connections that no longer
    /// bring anything are closed, a step at a time, down to those that do.
    @Test func whatStopsPayingIsGivenBack() {
        var simulation = Simulation(.adaptive(max: 256))
        simulation.run(120, Self.line(of: 200))
        #expect(simulation.target >= 190)
        simulation.run(900, Self.line(of: 40))
        #expect((40...46).contains(simulation.target))
        // Never below what is worth keeping.
        simulation.run(3000, Self.line(of: 40))
        #expect((40...46).contains(simulation.target))
        var paying = Simulation(.adaptive(max: 256))
        paying.run(3000) { Double($0) * 250_000 }
        #expect(paying.target == 256)
        #expect(paying.targets.min()! >= 10)
    }

    @Test func aSpeedThatComesAndGoesDoesNotMislead() {
        for _ in 0..<20 {
            var paying = Simulation(.adaptive(max: 256))
            paying.noise = 0.1
            paying.run(600) { Double($0) * 250_000 }
            #expect(paying.target >= 200)
            var full = Simulation(.adaptive(max: 256))
            full.noise = 0.1
            full.run(600, Self.line(of: 40))
            #expect((30...64).contains(full.target))
        }
    }

    @Test func limitedWindowsAreIgnored() {
        var simulation = Simulation()
        simulation.isLimited = true
        simulation.run(30) { _ in 1e6 }
        #expect(simulation.target == 8)
        #expect(simulation.controller.best == nil)
    }

    @Test func fixedNeverClimbsAndCeilingHolds() {
        var fixed = Simulation(.fixed(5))
        fixed.run(15) { Double($0) }
        #expect(fixed.target == 5)
        var capped = Simulation(.adaptive(max: 256))
        capped.ceiling = 9
        capped.run(60) { Double($0) * 1e6 }
        #expect(capped.target == 9)
        // The ceiling rose: no hold is in the way.
        capped.ceiling = 256
        capped.run(5) { Double($0) * 1e6 }
        #expect(capped.target > 9)
    }

    /// What an earlier download found is tried at half first: it may have been found on a faster line.
    @Test func aRememberedCountIsNotTakenOnTrust() {
        var right = Simulation(.adaptive(max: 256), start: 200, isRemembered: true)
        right.run(10) { Double($0) * 250_000 }
        #expect(right.targets == [100, 200])
        right.run(20) { Double($0) * 250_000 }
        #expect(right.target == 256)

        var stale = Simulation(.adaptive(max: 256), start: 200, isRemembered: true)
        stale.run(120, Self.line(of: 40))
        #expect(stale.targets.prefix(4) == [100, 50, 25, 50])
        #expect((40...52).contains(stale.target))

        var fresh = Simulation(.adaptive(max: 256), start: 200)
        fresh.run(4, Self.line(of: 40))
        #expect(fresh.targets.isEmpty)
        var small = Simulation(start: 16, isRemembered: true)
        small.run(5) { Double($0) * 250_000 }
        #expect(small.targets == [24])
    }

    @Test func aRefusalEndsWhatWasBeingTried() {
        var simulation = Simulation(.adaptive(max: 256))
        simulation.run(14) { Double($0) * 250_000 }
        #expect(simulation.target == 68)
        simulation.controller.refused(allowed: 44, now: simulation.now)
        simulation.ceiling = 44
        simulation.run(600) { Double($0) * 250_000 }
        #expect(simulation.target == 44)
        simulation.controller.limit(to: 100, now: simulation.now)
        #expect(simulation.target == 44)
    }

    @Test func whatAStepMustBring() {
        // Two more on eight: a quarter more connections, so a sixteenth more speed at least.
        #expect(AdaptiveController.pays(from: 8, to: 10, before: 100, after: 106).isKept == false)
        #expect(AdaptiveController.pays(from: 8, to: 10, before: 100, after: 107).isKept)
        #expect(AdaptiveController.pays(from: 8, to: 10, before: 100, after: 107).isProven == false)
        #expect(AdaptiveController.pays(from: 8, to: 10, before: 100, after: 116).isProven)
        // Twice as many must bring a quarter more.
        #expect(AdaptiveController.pays(from: 64, to: 128, before: 100, after: 120).isKept == false)
        #expect(AdaptiveController.pays(from: 64, to: 128, before: 100, after: 125).isKept)
        // A small step still has to show above the noise.
        #expect(AdaptiveController.pays(from: 64, to: 72, before: 100, after: 102).isKept == false)
        #expect(AdaptiveController.pays(from: 64, to: 72, before: 100, after: 104).isKept)
        #expect((1...256).allSatisfy { AdaptiveController.smallestStep(above: $0) * 8 >= min($0, 16) })
    }

    @Test func refusals() {
        var limit = HostLimit()
        func refuse(_ working: Int, _ at: Duration, _ now: Duration, _ retry: Duration? = nil) -> Int? {
            limit.refuse(working: working, requestedAt: at, retryAfter: retry, backOff: { BackOff.delay(attempt: $0, jitter: 1) }, now: now)
        }
        // Six are being answered when the seventh is refused: six it is.
        #expect(refuse(6, .zero, .seconds(1), .seconds(500)) == 6)
        #expect(limit.notBefore == .seconds(121))
        // Same burst.
        #expect(refuse(7, .zero, .milliseconds(1010)) == nil)
        #expect(limit.ceiling(at: .seconds(300)) == 6)
        #expect(limit.ceiling(at: .seconds(302)) == nil)
        #expect(refuse(4, .seconds(200), .seconds(201)) == 4)
        #expect(refuse(1, .seconds(210), .seconds(211)) == 1)
        #expect(limit.ceiling(at: .seconds(100_000)) == 1)
    }

    /// A request that was under way when another was refused may still be answered. The host takes
    /// that connection, so it counts.
    @Test func answersAfterARefusalRaiseTheCeiling() {
        var limit = HostLimit()
        func refuse(_ working: Int, _ now: Duration) -> Int? {
            limit.refuse(working: working, requestedAt: now, retryAfter: nil, backOff: { _ in .zero }, now: now)
        }
        #expect(refuse(36, .seconds(1)) == 36)
        limit.delivered(working: 38, now: .seconds(2))
        limit.delivered(working: 40, now: .seconds(3))
        #expect(limit.ceiling(at: .seconds(4)) == 40)
        // Later answers are no news about that refusal.
        limit.delivered(working: 50, now: .seconds(20))
        #expect(limit.ceiling(at: .seconds(21)) == 40)
        // Never above what an earlier refusal showed.
        #expect(refuse(30, .seconds(30)) == 30)
        limit.delivered(working: 44, now: .seconds(31))
        #expect(limit.ceiling(at: .seconds(32)) == 40)

        let remembered = HostLimit(remembered: 12)
        #expect(remembered.ceiling(at: .seconds(100_000)) == 12)
        #expect(!remembered.everRefused)
    }

    @Test func aHostIsSharedByItsDownloads() {
        #expect(HostBudget.share(of: 256, others: []) == 256)
        #expect(HostBudget.share(of: 256, others: [256]) == 128)
        #expect(HostBudget.share(of: 256, others: [200, 200, 200, 200, 200, 200]) == 36)
        // What one does not want goes to the others.
        #expect(HostBudget.share(of: 256, others: [8]) == 248)
        #expect(HostBudget.share(of: 256, others: [8, 200]) == 124)
        #expect(HostBudget.share(of: 4, others: [9, 9, 9, 9, 9, 9, 9, 9]) == 1)

        let budget = HostBudget(perHost: 24)
        let (first, second) = (Job.ID(), Job.ID())
        #expect(budget.update(first, wants: ["a": 32]) == ["a": 24])
        #expect(budget.update(second, wants: ["a": 8, "b": 8]) == ["a": 12, "b": 24])
        #expect(budget.update(first, wants: ["a": 32]) == ["a": 16])
        #expect(budget.update(second, wants: ["a": 12]) == ["a": 12])
        #expect(budget.update(first, wants: ["a": 16]) == ["a": 12])
        budget.leave(second)
        #expect(budget.update(first, wants: ["a": 12]) == ["a": 24])
    }

    @Test func aPieceIsWorthFourSecondsOfOneConnection() {
        #expect(JobState.minSplit(bytesPerSecond: 0, connections: 0) == 4 * MiB)
        #expect(JobState.minSplit(bytesPerSecond: 80e6, connections: 8) == 4 * MiB)
        // 256 connections of 200 kB/s each: a piece of 4 MiB would last one of them 20 s.
        #expect(JobState.minSplit(bytesPerSecond: 51.2e6, connections: 256) == 768 * 1024)
        #expect(JobState.minSplit(bytesPerSecond: 20_000, connections: 4) == 512 * 1024)
    }

    @Test func backOffSequence() {
        #expect((1...8).map { BackOff.delay(attempt: $0, jitter: 1) } == [1, 2, 4, 8, 16, 30, 30, 30].map { .seconds($0) })
        #expect(BackOff.delay(attempt: 1000, jitter: 1.2) == .seconds(36))
    }

    @Test func meterReadsRightFromTheStart() {
        var meter = SpeedMeter()
        for _ in 0..<4 { meter.add(bytes: 250_000, over: .milliseconds(250)) }
        #expect(abs(meter.bytesPerSecond - 1_000_000) < 1)
    }
}
