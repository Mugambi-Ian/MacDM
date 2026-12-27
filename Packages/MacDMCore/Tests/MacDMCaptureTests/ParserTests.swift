import Foundation
import Testing
@testable import MacDMCapture

@Suite struct ParserTests {
    private func parse(_ text: String, chunk: Int = .max) -> HTTPRequestParser {
        var parser = HTTPRequestParser()
        var rest = Data(text.utf8)
        while !rest.isEmpty {
            parser.feed(Data(rest.prefix(chunk)))
            rest = Data(rest.dropFirst(chunk))
        }
        return parser
    }

    @Test(arguments: [1, 2, 3, 7, 1000]) func readsARequestInAnyPieces(chunk: Int) throws {
        let parser = parse("POST /v1/jobs HTTP/1.1\r\nHost:  h \t\r\nX-A:\r\nContent-Length: 5\r\n\r\nhelloEXTRA", chunk: chunk)
        #expect(parser.isComplete)
        let head = try #require(parser.head)
        #expect(head.method == "POST" && head.target == "/v1/jobs" && head.contentLength == 5)
        #expect(head["host"] == "h" && head["x-a"] == "" && head["missing"] == nil)
        #expect(parser.body == Data("hello".utf8))
    }

    @Test func limitsAreExact() {
        func requestLine(_ length: Int) -> String {
            let fixed = "GET / HTTP/1.1\r\n".utf8.count
            return "GET /\(String(repeating: "a", count: length - fixed)) HTTP/1.1\r\n\r\n"
        }
        #expect(parse(requestLine(8192)).isComplete)
        #expect(parse(requestLine(8193)).hasFailed)

        func headers(_ count: Int) -> String { String(repeating: "A: 1\r\n", count: count) }
        #expect(parse("GET / HTTP/1.1\r\n\(headers(64))\r\n").isComplete)
        #expect(parse("GET / HTTP/1.1\r\n\(headers(65))\r\n").hasFailed)

        // The block counts its closing empty line.
        func block(_ length: Int) -> String {
            "GET / HTTP/1.1\r\nA: \(String(repeating: "b", count: length - 7))\r\n\r\n"
        }
        #expect(parse(block(16384)).isComplete)
        #expect(parse(block(16385)).hasFailed)
        // Without any line end the limit still holds.
        #expect(parse("GET /" + String(repeating: "a", count: 8188), chunk: 100).hasFailed)
        #expect(parse("GET / HTTP/1.1\r\n" + String(repeating: "a", count: 16385), chunk: 100).hasFailed)
    }

    @Test func bodyLengths() {
        func post(_ length: String, body: String = "") -> HTTPRequestParser {
            parse("POST / HTTP/1.1\r\nContent-Length: \(length)\r\n\r\n\(body)")
        }
        #expect(post("0").isComplete)
        #expect(post("262144", body: String(repeating: "x", count: 262_144)).isComplete)
        let tooLong = post("262145", body: String(repeating: "x", count: 262_145))
        #expect(!tooLong.isComplete && !tooLong.hasFailed && tooLong.body.isEmpty)
        #expect(post("99999999999999999999").head?.contentLength == .max)
        for bad in ["", "-1", "+5", "5, 5", "0x5", "5 5", "５"] { #expect(post(bad).hasFailed, "\(bad)") }
        #expect(parse("GET / HTTP/1.1\r\nContent-Length: 1\r\n\r\nx").hasFailed)
    }

    @Test func C9_tenThousandRandomInputs() {
        var random = SeededGenerator(state: 0x5EED)
        var growth: [Int] = []
        var completed = 0, failed = 0
        // At least 12,000 inputs. Other tests share the process and its memory figure, so when no
        // round has been quiet yet the run goes on: their memory comes and goes, a leak shows in
        // every round.
        var round = 0
        while round < 6 || (round < 30 && (growth.min() ?? .max) >= 1 << 20) {
            defer { round += 1 }
            let before = Self.footprint()
            for _ in 0..<2_000 {
                autoreleasepool {
                    var parser = HTTPRequestParser()
                    var rest = Self.randomInput(&random)
                    while !rest.isEmpty {
                        let count = Int.random(in: 1...max(1, rest.count), using: &random)
                        parser.feed(Data(rest.prefix(count)))
                        rest = Data(rest.dropFirst(count))
                    }
                    #expect(parser.bufferedBytes <= HTTPRequestParser.maximumBody + 24 * 1024)
                    if parser.isComplete {
                        completed += 1
                        // Whatever the parser lets through must also be safe for the next steps.
                        _ = parser.head.map { RequestGate.check($0, port: 1) }
                        _ = try? JobsPayload(parser.body)
                    }
                    if parser.hasFailed { failed += 1 }
                }
            }
            // The first round fills caches.
            if round > 0 { growth.append(Self.footprint() - before) }
        }
        #expect(completed > 100 && failed > 1_000)
        #expect((growth.min() ?? .max) < 1 << 20, "bytes gained in each round: \(growth)")
    }

    /// A third pure noise, a third damaged requests, a third noise inside a sound frame.
    private static func randomInput(_ random: inout SeededGenerator) -> Data {
        func noise(_ limit: Int, _ random: inout SeededGenerator) -> Data {
            Data((0..<Int.random(in: 0...limit, using: &random)).map { _ in UInt8.random(in: .min ... .max, using: &random) })
        }
        let body = #"{"jobs":[{"url":"https://example.com/a.zip","headers":[["A","b"]],"size":5}],"browser":"X"}"#
        var valid = Data("""
            POST /v1/jobs HTTP/1.1\r\nHost: 127.0.0.1:1\r\nOrigin: chrome-extension://abc\r\n\
            Content-Type: application/json\r\nContent-Length: \(body.utf8.count)\r\n\r\n\(body)
            """.utf8)
        switch Int.random(in: 0..<3, using: &random) {
        case 0: return noise(400, &random)
        case 1:
            for _ in 0..<Int.random(in: 0...4, using: &random) {
                let index = Int.random(in: 0..<valid.count, using: &random)
                switch Int.random(in: 0..<3, using: &random) {
                case 0: valid[index] = UInt8.random(in: .min ... .max, using: &random)
                case 1: valid.remove(at: index)
                default: valid.insert(contentsOf: noise(20, &random), at: index)
                }
                valid = Data(valid)
            }
            return valid
        default:
            let content = noise(300, &random)
            return Data("POST / HTTP/1.1\r\nContent-Length: \(content.count)\r\n\r\n".utf8) + content
        }
    }

    private static func footprint() -> Int {
        var info = task_vm_info_data_t()
        var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<natural_t>.size)
        let result = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count)
            }
        }
        return result == KERN_SUCCESS ? Int(info.phys_footprint) : 0
    }
}
