import Foundation

/// Fixture feeds written for these tests. Addresses are on `example.invalid`: nothing fetches them.
enum Fixtures {
    static let base = URL(string: "http://127.0.0.1:1/feeds/main.xml")!

    static func rss(title: String = "Test Feed", _ items: [String], extraNamespaces: String = "") -> String {
        """
        <?xml version="1.0" encoding="UTF-8"?>
        <rss version="2.0" xmlns:media="http://search.yahoo.com/mrss/"
             xmlns:atom="http://www.w3.org/2005/Atom" \(extraNamespaces)>
          <channel><title>\(title)</title>
        \(items.joined(separator: "\n"))
          </channel>
        </rss>
        """
    }

    /// Item `n`, published `n` minutes after noon; a higher number is newer.
    static func item(_ n: Int, title: String? = nil, guid: String? = nil, url: String? = nil, length: Int? = 1000,
                     type: String = "audio/mpeg") -> String {
        let address = url ?? "http://example.invalid/files/episode\(n).mp3"
        let size = length.map { "length=\"\($0)\"" } ?? ""
        return """
        <item><title>\(title ?? "Episode \(n)")</title><guid>\(guid ?? "guid-\(n)")</guid>
        <link>http://example.invalid/pages/\(n)</link>
        <pubDate>Thu, 01 Jan 2026 12:\(String(format: "%02d", n % 60)):00 GMT</pubDate>
        <enclosure url="\(address)" \(size) type="\(type)"/></item>
        """
    }

    static let atom = """
    <?xml version="1.0" encoding="utf-8"?>
    <feed xmlns="http://www.w3.org/2005/Atom" xml:base="http://example.invalid/releases/">
      <title>Releases</title>
      <entry>
        <id>urn:release:2</id><title type="html">Version &lt;b&gt;2&lt;/b&gt;</title>
        <updated>2026-03-02T10:00:00+02:00</updated>
        <link rel="alternate" href="notes/2"/>
        <link rel="enclosure" href="app-2.dmg" length="2048" type="application/x-apple-diskimage"/>
      </entry>
      <entry>
        <id>urn:release:1</id><title>Version 1</title>
        <published>2026-02-01T09:30:00.250Z</published><updated>2026-05-01T00:00:00Z</updated>
        <link rel="enclosure" href="/old/app-1.dmg"/>
      </entry>
    </feed>
    """

    static let mediaRSS = rss([
        """
        <item><title>Video one</title><guid>v1</guid>
        <media:content url="http://example.invalid/v/one.mp4" fileSize="5000" type="video/mp4"/></item>
        """,
        """
        <item><title>Video two</title><guid>v2</guid>
        <media:group>
          <media:content url="http://example.invalid/v/two-low.mp4" fileSize="10" type="video/mp4"/>
          <media:content url="http://example.invalid/v/two-high.mp4" fileSize="90" type="video/mp4" isDefault="true"/>
        </media:group></item>
        """,
    ])

    static let rdf = """
    <?xml version="1.0"?>
    <rdf:RDF xmlns:rdf="http://www.w3.org/1999/02/22-rdf-syntax-ns#" xmlns="http://purl.org/rss/1.0/"
             xmlns:dc="http://purl.org/dc/elements/1.1/" xmlns:enc="http://purl.oclc.org/net/rss_2.0/enc#">
      <channel rdf:about="http://example.invalid/"><title>Old style</title></channel>
      <item rdf:about="http://example.invalid/item/1">
        <title>First</title><link>http://example.invalid/item/1</link><dc:date>2026-04-05</dc:date>
        <enc:enclosure rdf:resource="http://example.invalid/a.zip" enc:type="application/zip" enc:length="77"/>
      </item>
    </rdf:RDF>
    """

    static let magnet = "magnet:?xt=urn:btih:0123456789abcdef0123456789abcdef01234567&amp;dn=A+File%20Name&amp;tr=udp%3A%2F%2Ft.example.invalid"
    static let magnetAddress = magnet.replacingOccurrences(of: "&amp;", with: "&")

    static let torrents = rss([
        item(1, url: "http://example.invalid/t/one.torrent", type: "application/x-bittorrent"),
        "<item><title>Magnet enclosure</title><guid>m1</guid><enclosure url=\"\(magnet)\"/></item>",
        "<item><title>Magnet link only</title><guid>m2</guid><link>\(magnet.replacingOccurrences(of: "0123", with: "9999"))</link></item>",
    ])
}
