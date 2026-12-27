import Foundation
import MacDMModels

typealias PeerValue = TorrentProgress.PeerRow

enum PeerColumn: String, CaseIterable, Sendable {
    case address, client, flags, progress, download, upload, encrypted, connection, source

    var title: String {
        switch self {
        case .address: String(localized: "Address")
        case .client: String(localized: "Client")
        case .flags: String(localized: "Flags")
        case .progress: String(localized: "Progress")
        case .download: String(localized: "Down")
        case .upload: String(localized: "Up")
        case .encrypted: String(localized: "Encrypted")
        case .connection: String(localized: "Connection")
        case .source: String(localized: "Found through")
        }
    }

    func compare(_ a: PeerValue, _ b: PeerValue) -> ComparisonResult {
        func order<T: Comparable>(_ x: T, _ y: T) -> ComparisonResult {
            x < y ? .orderedAscending : y < x ? .orderedDescending : .orderedSame
        }
        return switch self {
        case .address: a.address.localizedStandardCompare(b.address)
        case .client: a.client.localizedStandardCompare(b.client)
        case .flags: PeerFlags.letters(a.flags).localizedStandardCompare(PeerFlags.letters(b.flags))
        case .progress: order(a.progress, b.progress)
        case .download: order(a.downloadBytesPerSecond, b.downloadBytesPerSecond)
        case .upload: order(a.uploadBytesPerSecond, b.uploadBytesPerSecond)
        case .encrypted: order(a.isEncrypted ? 1 : 0, b.isEncrypted ? 1 : 0)
        case .connection: PeerColumn.connectionText(a).localizedStandardCompare(PeerColumn.connectionText(b))
        case .source: PeerColumn.sourceText(a).localizedStandardCompare(PeerColumn.sourceText(b))
        }
    }

    /// How this Mac learned of the peer.
    static func sourceText(_ peer: PeerValue) -> String {
        switch peer.source {
        case .tracker: String(localized: "Tracker")
        case .magnet: String(localized: "Magnet link")
        case .dht: String(localized: "DHT")
        case .exchange: String(localized: "Peer exchange")
        case .local: String(localized: "Local discovery")
        case .incoming: String(localized: "It connected here")
        case .resume: String(localized: "Known from before")
        case nil: String(localized: "Added by you")
        }
    }

    /// "TCP", or "uTP, incoming".
    static func connectionText(_ peer: PeerValue) -> String {
        let transport = peer.transport == .utp ? "uTP" : "TCP"
        return peer.flags.contains(.incoming) ? String(localized: "\(transport), incoming") : transport
    }
}

struct PeerSort: Equatable, Sendable {
    var column: PeerColumn
    var ascending: Bool

    /// "Sorted by Down, descending", for VoiceOver.
    var announcement: String {
        ascending ? String(localized: "Sorted by \(column.title), ascending")
            : String(localized: "Sorted by \(column.title), descending")
    }
}

/// The letters of the peer table, with what each means.
enum PeerFlags {
    static let order: [PeerValue.Flag] = [.incoming, .interested, .choking, .unchoked, .optimistic, .snubbed, .seed]

    static func letter(_ flag: PeerValue.Flag) -> String {
        switch flag {
        case .incoming: "I"
        case .interested: "W"
        case .choking: "C"
        case .unchoked: "U"
        case .optimistic: "O"
        case .snubbed: "S"
        case .seed: "F"
        }
    }

    static func meaning(_ flag: PeerValue.Flag) -> String {
        switch flag {
        case .incoming: String(localized: "The peer connected to this Mac")
        case .interested: String(localized: "The peer wants data from this Mac")
        case .choking: String(localized: "The peer is not sending to this Mac")
        case .unchoked: String(localized: "This Mac lets the peer download")
        case .optimistic: String(localized: "Being tried out for a while")
        case .snubbed: String(localized: "Has stopped sending what was asked")
        case .seed: String(localized: "Has every piece")
        }
    }

    static func letters(_ flags: Set<PeerValue.Flag>) -> String {
        order.filter(flags.contains).map(letter).joined()
    }

    static func spoken(_ flags: Set<PeerValue.Flag>) -> String {
        let meanings = order.filter(flags.contains).map(meaning)
        return meanings.isEmpty ? String(localized: "No flags") : meanings.formatted(.list(type: .and))
    }
}
