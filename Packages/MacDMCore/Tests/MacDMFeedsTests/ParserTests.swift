import Foundation
import MacDMModels
import Testing
@testable import MacDMFeeds

@Suite struct ParserTests {
    private func parse(_ text: String) throws -> ParsedFeed {
        try FeedParser.parse(Data(text.utf8), feedID: UUID(), baseURL: Fixtures.base)
    }

    @Test func rss1WithDublinCoreAndEnclosureModule() throws {
        let parsed = try parse(Fixtures.rdf)
        #expect(parsed.title == "Old style")
        let item = try #require(parsed.items.first)
        #expect(item.id == "http://example.invalid/item/1")
        #expect(item.published == MacDMJSON.date(from: "2026-04-05T00:00:00Z"))
        #expect(item.enclosures == [Enclosure(url: URL(string: "http://example.invalid/a.zip")!, length: 77, type: "application/zip")])
    }

    @Test func itemIdFallsBackToEnclosureThenLink() throws {
        let parsed = try parse(Fixtures.rss([
            "<item><enclosure url=\"http://example.invalid/a.mp3\"/><link>http://example.invalid/p</link></item>",
            "<item><link>http://example.invalid/q</link></item>",
            "<item><title>nothing to name it by</title></item>",
            "<item><guid>same</guid></item>", "<item><guid>same</guid></item>",
        ]))
        #expect(parsed.items.map(\.id) == ["http://example.invalid/a.mp3", "http://example.invalid/q", "same"])
        #expect(parsed.items[1].state == .skipped(reason: "no downloadable file"))
    }

    @Test func onlyWebAndMagnetAddressesAreKept() throws {
        let parsed = try parse(Fixtures.rss([
            """
            <item><guid>x</guid><enclosure url="file:///etc/passwd"/><enclosure url="ftp://example.invalid/a"/>
            <enclosure url="data:text/plain,hi"/><enclosure url="javascript:alert(1)"/><enclosure url="../up/b.mp3"/>
            <enclosure url="b.mp3"/></item>
            """,
        ]))
        #expect(parsed.items[0].enclosures.map(\.url.absoluteString)
            == ["http://127.0.0.1:1/up/b.mp3", "http://127.0.0.1:1/feeds/b.mp3"])
    }

    @Test func mediaImagesGiveWayToTheFileAndAtomLinkInRSSIsRead() throws {
        let parsed = try parse(Fixtures.rss([
            """
            <item><guid>a</guid><media:content url="http://example.invalid/cover.jpg" medium="image"/>
            <enclosure url="http://example.invalid/show.mp3"/></item>
            """,
            "<item><guid>b</guid><atom:link rel=\"enclosure\" href=\"http://example.invalid/c.zip\" length=\"9\"/></item>",
            "<item><guid>c</guid><media:content url=\"http://example.invalid/photo.jpg\" type=\"image/jpeg\"/></item>",
        ]))
        #expect(parsed.items.map { $0.enclosures.map(\.url.lastPathComponent) } == [["show.mp3"], ["c.zip"], ["photo.jpg"]])
    }

    @Test func commonMalformationsAreRepaired() throws {
        let text = "\n\n  <?xml version=\"1.0\"?>\n<!DOCTYPE rss PUBLIC \"-//x\" \"http://example.invalid/rss.dtd\">\n"
            + "<rss><channel><title>A &amp; B&nbsp;&mdash; R&D &bogus; &#8; \u{1}</title>"
            + "<item><guid>1</guid><title><![CDATA[<b> & ]]></title>"
            + "<enclosure url=\"http://example.invalid/f?a=1&b=2\"/></item></channel></rss>\n<br/>junk &"
        let parsed = try parse(text)
        #expect(parsed.title == "A & B — R&D &bogus;")
        #expect(parsed.items[0].title == "<b> &")
        #expect(parsed.items[0].enclosures[0].url.absoluteString == "http://example.invalid/f?a=1&b=2")
    }

    @Test func undeclaredPrefixesOfKnownVocabulariesStillWork() throws {
        let parsed = try parse("""
            <rss><channel><item><guid>1</guid>
            <media:content url="http://example.invalid/v.mp4"/></item></channel></rss>
            """)
        #expect(parsed.items[0].enclosures.count == 1)
    }

    @Test(arguments: [String.Encoding.utf16, .utf16LittleEndian, .isoLatin1, .windowsCP1252])
    func otherEncodings(_ encoding: String.Encoding) throws {
        let name = encoding == .isoLatin1 ? "ISO-8859-1" : encoding == .windowsCP1252 ? "windows-1252" : "UTF-16"
        let text = "<?xml version=\"1.0\" encoding=\"\(name)\"?><rss><channel><title>Café</title></channel></rss>"
        let data = try #require(text.data(using: encoding))
        #expect(try FeedParser.parse(data, feedID: UUID(), baseURL: Fixtures.base).title == "Café")
    }

    @Test func latin1BytesInAFeedClaimingUTF8() throws {
        var data = Data("<?xml version=\"1.0\" encoding=\"utf-8\"?><rss><channel><title>Caf".utf8)
        data.append(0xE9)
        data.append(contentsOf: Data("</title></channel></rss>".utf8))
        #expect(try FeedParser.parse(data, feedID: UUID(), baseURL: Fixtures.base).title == "Café")
    }

    @Test func limits() {
        var limits = SafeXML.Limits()
        limits.maxDepth = 5
        limits.maxElements = 20
        limits.maxBytes = 1_000
        limits.maxTextBytes = 4
        let deep = String(repeating: "<a>", count: 6) + String(repeating: "</a>", count: 6)
        #expect(throws: SafeXML.Failure.tooDeep) { try SafeXML.parse(Data(deep.utf8), limits: limits) }
        let wide = "<a>" + String(repeating: "<b/>", count: 30) + "</a>"
        #expect(throws: SafeXML.Failure.tooManyElements) { try SafeXML.parse(Data(wide.utf8), limits: limits) }
        #expect(throws: SafeXML.Failure.tooLarge) { try SafeXML.parse(Data(count: 1_001), limits: limits) }
        #expect(throws: SafeXML.Failure.empty) { try SafeXML.parse(Data("  ".utf8), limits: limits) }
        #expect(throws: SafeXML.Failure.entities) {
            try SafeXML.parse(Data("<!DOCTYPE a [<!ENTITY b 'c'>]><a/>".utf8), limits: limits)
        }
        #expect((try? SafeXML.parse(Data("<a>abcdefgh</a>".utf8), limits: limits))?.text == "abcd")
        #expect(throws: (any Error).self) { try SafeXML.parse(Data("<a><!ENTITY b 'c'></a>".utf8)) }
        #expect(throws: (any Error).self) { try SafeXML.parse(Data("<a/><!-- never closed".utf8)) }
    }

    @Test func extensionElementsAndAttributesArePreservedForSearchResults() throws {
        let text = """
            <rss xmlns:torznab="http://torznab.com/schemas/2015/feed" xmlns:x="urn:x" version="2.0"><channel>
            <item><title>Result</title><guid>r1</guid><size>123</size>
            <enclosure url="http://example.invalid/dl?id=1" type="application/x-bittorrent" length="123"/>
            <torznab:attr name="seeders" value="12"/><torznab:attr name="infohash" value="ab"/>
            <x:thing x:kind="k" plain="p">v</x:thing></item></channel></rss>
            """
        let feed = try SyndicationFeed.parse(Data(text.utf8), baseURL: Fixtures.base)
        let element = try #require(feed.entries.first).element
        let attributes = element.children("attr", namespace: SafeXML.Namespace.torznab)
        #expect(attributes.map { $0.attribute("name") } == ["seeders", "infohash"])
        #expect(attributes[0].attribute("value") == "12")
        #expect(element.first("size")?.text == "123")
        let thing = try #require(element.first("thing", namespace: "urn:x"))
        #expect(thing.attribute("kind", namespace: "urn:x") == "k" && thing.attribute("plain") == "p" && thing.text == "v")
        // A Torznab error reply is not a feed, but its root can still be read.
        let error = Data("<error code=\"100\" description=\"Bad key\"/>".utf8)
        #expect(throws: FeedError.notAFeed) { try SyndicationFeed.parse(error, baseURL: Fixtures.base) }
        #expect(try SafeXML.parse(error).attribute("description") == "Bad key")
    }

    @Test(arguments: [
        ("Thu, 01 Jan 2026 12:00:00 GMT", "2026-01-01T12:00:00Z"),
        ("Thu, 1 Jan 2026 12:00 +0100", "2026-01-01T11:00:00Z"),
        ("01 January 2026 12:00:00 EST", "2026-01-01T17:00:00Z"),
        ("Wed, 01-Jan-26 12:00:00 -05:30", "2026-01-01T17:30:00Z"),
        ("2026-01-01T12:00:00+02:00", "2026-01-01T10:00:00Z"),
        ("2026-01-01 12:00:00Z", "2026-01-01T12:00:00Z"),
        ("2024-02-29", "2024-02-29T00:00:00Z"),
        ("yesterday", nil), ("Thu, 99 Jan 2026 12:00 GMT", nil), ("2026-13-01", nil), ("", nil),
    ] as [(String, String?)])
    func dates(_ text: String, _ expected: String?) {
        #expect(FeedDate.parse(text) == expected.flatMap(MacDMJSON.date(from:)))
    }

    @Test func aRunawayExpressionGivesUpOnTheCautiousSide() throws {
        let filter = try #require(FeedFilter("/^(a+)+$/"))
        let title = String(repeating: "a", count: 900) + "!"
        // Other work can only make it slower, so one slow try does not count.
        var isQuick = false
        for _ in 0..<20 where !isQuick {
            let started = ContinuousClock.now
            #expect(!filter.matches(title, ifUndecided: false))
            isQuick = ContinuousClock.now - started < .seconds(5)
        }
        #expect(isQuick)
        #expect(FeedFilter("/[/")?.isValid == false)
        #expect(FeedFilter("/a/")?.isValid == true)
        #expect(FeedFilter(" ") == nil)
    }

    @Test func aLongIdIsStoredAsADigest() throws {
        let parsed = try parse(Fixtures.rss(["<item><guid>\(String(repeating: "g", count: 5_000))</guid></item>"]))
        #expect(parsed.items[0].id.hasPrefix("sha256:") && parsed.items[0].id.count == 39)
    }

    // MARK: Fuzzing

    /// Deterministic, so that a failure can be run again.
    private struct Random: RandomNumberGenerator {
        var state: UInt64
        mutating func next() -> UInt64 {
            state &+= 0x9E37_79B9_7F4A_7C15
            var z = state
            z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
            z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
            return z ^ (z >> 31)
        }
    }

    private func check(_ data: Data) {
        do {
            let parsed = try FeedParser.parse(data, feedID: UUID(), baseURL: Fixtures.base)
            #expect(parsed.items.count <= SyndicationFeed.maximumEntries)
            for item in parsed.items {
                #expect(item.title.count <= 1_000)
                #expect(item.enclosures.count <= 8)
                #expect(item.enclosures.allSatisfy { $0.url.isWebURL || $0.url.scheme?.lowercased() == "magnet" })
            }
        } catch {
            #expect(error is FeedError)
        }
    }

    @Test func fuzzMutatedFeeds() {
        var random = Random(state: 24)
        let pieces = ["<", ">", "&", ";", "\"", "'", "/", "]", "[", "<!--", "-->", "<![CDATA[", "]]>", "<!DOCTYPE ",
                      "<!ENTITY ", "<?", "?>", "xmlns:", "xml:base=\"", "&#x", "&#", "\u{0}", "é", ":", "=",
                      "<item>", "</item>", "<enclosure url=\"", "magnet:?", "http://"]
        let seeds = [Fixtures.atom, Fixtures.mediaRSS, Fixtures.rdf, Fixtures.torrents].map { Array($0.utf8) }
        for _ in 0..<3_000 {
            var bytes = seeds[Int.random(in: 0..<seeds.count, using: &random)]
            for _ in 0..<Int.random(in: 1...8, using: &random) {
                guard !bytes.isEmpty else { break }
                let at = Int.random(in: 0..<bytes.count, using: &random)
                switch Int.random(in: 0..<5, using: &random) {
                case 0: bytes[at] = UInt8.random(in: 0...255, using: &random)
                case 1: bytes.insert(contentsOf: Array(pieces.randomElement(using: &random)!.utf8), at: at)
                case 2: bytes.removeSubrange(at..<min(bytes.count, at + Int.random(in: 1...40, using: &random)))
                case 3: bytes.removeSubrange(at...)
                default: bytes.insert(contentsOf: bytes[at..<min(bytes.count, at + 200)], at: at)
                }
            }
            check(Data(bytes))
        }
    }

    @Test func fuzzRandomBytesAndDates() {
        var random = Random(state: 10)
        let alphabet = Array("<>&;!?-[]/:=\"' abz019+TZ,.\n".utf8) + [0, 0xFF, 0xFE, 0xEF, 0xBB, 0xC3]
        for round in 0..<3_000 {
            let count = Int.random(in: 0..<200, using: &random)
            let bytes = (0..<count).map { _ in
                round % 2 == 0 ? UInt8.random(in: 0...255, using: &random) : alphabet.randomElement(using: &random)!
            }
            check(Data(bytes))
            _ = FeedDate.parse(String(decoding: bytes.prefix(40), as: UTF8.self))
        }
    }
}
