import Foundation
import MacDMModels

/// A parsed `magnet:` URI (spec/13 section 8.2 step 1).
struct MagnetLink: Sendable, Equatable {
    var infoHash: InfoHash
    /// `dn`, sanitised.
    var displayName: String?
    /// One tier each.
    var trackers: [[String]]
    var webSeeds: [String]
    /// `x.pe`. Only address literals; a host name would mean a DNS query for an unknown party.
    var peers: [PeerAddress]

    private static let maximumLength = 64 * 1024

    /// Throws `.invalidTorrent`.
    init(_ text: String) throws(EngineError) {
        let scheme = "magnet:?"
        let text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard text.utf8.count <= Self.maximumLength, text.lowercased().hasPrefix(scheme) else { throw .invalidTorrent("magnet link") }

        var hash: Digest20?
        var hashV2: Data?
        var name: String?
        var trackers: [String] = []
        var webSeeds: [String] = []
        var peers: [PeerAddress] = []
        for item in text.dropFirst(scheme.count).split(separator: "&") {
            let parts = item.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
            guard parts.count == 2 else { continue }
            // `tr.1`, `tr.2`... are allowed; `x.pe` keeps its dot.
            var key = parts[0].lowercased()
            if let dot = key.lastIndex(of: "."), Int(key[key.index(after: dot)...]) != nil { key = String(key[..<dot]) }
            guard let value = String(parts[1]).removingPercentEncoding else { continue }
            switch key {
            case "xt":
                let lower = value.lowercased()
                if lower.hasPrefix("urn:btih:") {
                    let code = String(value.dropFirst("urn:btih:".count))
                    hash = hash ?? Digest20(hex: code) ?? Digest20(base32: code)
                } else if lower.hasPrefix("urn:btmh:") {
                    // A multihash: SHA-256, 32 bytes.
                    let code = lower.dropFirst("urn:btmh:".count)
                    if hashV2 == nil, code.hasPrefix("1220") { hashV2 = Hash32(hex: String(code.dropFirst(4)))?.data }
                }
            case "dn":
                let shown = String(parts[1]).replacingOccurrences(of: "+", with: " ").removingPercentEncoding ?? value
                if name == nil, !shown.isEmpty { name = FileName.sanitise(shown) }
            case "tr": trackers.append(value)
            case "ws": webSeeds.append(value)
            case "x.pe": if peers.count < 100, let peer = PeerAddress(value), peer.port != 0 { peers.append(peer) }
            default: break
            }
        }
        guard hash != nil || hashV2 != nil else { throw .invalidTorrent("magnet link without an info-hash") }
        infoHash = InfoHash(checkedV1: hash, v2: hashV2)
        displayName = name
        self.trackers = Metainfo.cleanTiers(trackers.map { [$0] })
        self.webSeeds = Metainfo.cleanWebSeeds(webSeeds)
        self.peers = peers
    }

    func state(uri: String) -> TorrentState {
        TorrentState(infoHash: infoHash.hex, magnet: uri, metadataComplete: false, trackers: trackers, webSeeds: webSeeds,
                     infoHashV2: infoHash.v2Hex, infoHashV1: infoHash.v1?.hex)
    }
}
