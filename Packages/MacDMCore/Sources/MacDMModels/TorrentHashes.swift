import Foundation

// A torrent has a version 1 hash, a version 2 hash, or both (BEP 52), and may be named by any of them.
extension TorrentState {
    /// Lowercase: 40 characters of the version 1 hash, all 64 of the version 2 hash and its first 40,
    /// as far as they are known.
    public var knownHashes: Set<String> {
        let v2 = infoHashV2?.lowercased()
        return Set([infoHash.lowercased(), infoHashV1?.lowercased(), v2, v2.map { String($0.prefix(40)) }].compactMap(\.self))
    }

    /// `hash` in any of the forms of `knownHashes`.
    public func isKnown(as hash: String) -> Bool { knownHashes.contains(hash.lowercased()) }

    /// The same torrent, although perhaps added by another of its hashes.
    public func isSameTorrent(as other: TorrentState) -> Bool { !knownHashes.isDisjoint(with: other.knownHashes) }

    /// A magnet link with every known hash and nothing else.
    public var plainMagnet: String {
        // Without other knowledge the name of the job is a version 1 hash, unless it is the start of the other one.
        let short = infoHash.lowercased()
        let isStartOfV2 = metaVersion == .v2 || infoHashV2?.lowercased().hasPrefix(short) == true
        let v1 = infoHashV1?.lowercased() ?? (isStartOfV2 ? nil : short)
        let topics = [v1.map { "urn:btih:" + $0 }, infoHashV2.map { "urn:btmh:1220" + $0.lowercased() }].compactMap(\.self)
        return "magnet:?" + topics.map { "xt=" + $0 }.joined(separator: "&")
    }
}
