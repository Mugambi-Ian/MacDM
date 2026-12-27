import Foundation
import MacDMModels
import MacDMTestSupport
import Testing
@testable import MacDMSearch

/// Unmistakable, so that any appearance of it in an error or a description is found.
let secretKey = "kEy-SECRET-7f3a9"

let hashA = String(repeating: "a1", count: 20)
let hashB = String(repeating: "b2", count: 20)

/// A client whose sessions can reach this Mac only.
struct Fixture {
    let secrets = MemorySecretStore()
    let log = LoopbackGuard.Log()
    let client: SearchClient

    init(clock: any Clock<Duration> = ContinuousClock()) {
        let log = log
        client = SearchClient(secrets: secrets, clock: clock, configuration: {
            let configuration = URLSessionConfiguration.ephemeral
            LoopbackGuard.install(in: configuration, log: log)
            return configuration
        })
    }

    func source(_ name: String, _ url: URL, key: String? = nil) throws -> SearchSource {
        let source = SearchSource(displayName: name, baseURL: url)
        if let key { try secrets.set(key, for: .searchAPIKey(sourceID: source.id)) }
        return source
    }

    func search(_ query: String, _ sources: [SearchSource]) async -> SearchReport {
        var last = SearchReport(pending: -1)
        for await report in await client.search(query, sources: sources) { last = report }
        return last
    }
}

func magnetText(_ hash: String) -> String { "magnet:?xt=urn:btih:\(hash)&dn=Made+Up" }

func escape(_ text: String) -> String {
    text.replacing("&", with: "&amp;").replacing("<", with: "&lt;").replacing(">", with: "&gt;").replacing("\"", with: "&quot;")
}

func rss(_ items: [String]) -> String {
    """
    <?xml version="1.0" encoding="UTF-8"?>
    <rss version="2.0" xmlns:torznab="http://torznab.com/schemas/2015/feed">
    <channel><title>Made-up source</title>\(items.joined())</channel></rss>
    """
}

func item(_ title: String, hash: String? = hashA, seeders: Int? = 5, link: String? = nil, extra: String = "") -> String {
    var body = "<title>\(escape(title))</title>"
    if let link { body += "<enclosure url=\"\(escape(link))\" length=\"1234\" type=\"application/x-bittorrent\"/>" }
    if let hash { body += "<torznab:attr name=\"magneturl\" value=\"\(escape(magnetText(hash)))\"/>" }
    if let seeders { body += "<torznab:attr name=\"seeders\" value=\"\(seeders)\"/>" }
    return "<item>\(body)\(extra)</item>"
}

let capsReply = """
<?xml version="1.0"?><caps><server title="Made-up server"/><limits max="100"/>
<searching><search available="yes" supportedParams="q"/></searching>
<categories><category id="2000" name="One"/><category id="5000" name="Two"/></categories></caps>
"""

let wrongKeyReply = "<?xml version=\"1.0\"?><error code=\"100\" description=\"bad apikey \(secretKey)\"/>"

/// Everything a value can be printed as.
func printed(_ value: Any) -> String {
    var text = "\(value) \(String(reflecting: value))"
    dump(value, to: &text)
    if let error = value as? any Error { text += error.localizedDescription }
    return text
}
