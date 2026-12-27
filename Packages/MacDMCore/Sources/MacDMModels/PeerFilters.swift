import Foundation

/// The addresses torrents never connect to (spec/13 section 20.15), for Settings.
public struct BlocklistStatus: Sendable, Equatable {
    /// Ranges in the list that is stored. 0: there is none.
    public var rangeCount: Int
    /// Lines of it that made no sense.
    public var ignoredLines: Int
    /// When the stored list was imported or fetched.
    public var updatedAt: Date?
    /// Reading or fetching right now.
    public var isBusy: Bool
    /// Why the last fetch or load failed. The list before it stays in use.
    public var lastError: BlocklistError?
    /// The stored list cannot be used, as `lastError` says. No peer is contacted or let in until there is a
    /// good list, or the owner removes it or turns the blocklist off.
    public var refusesEverybody: Bool

    public init(rangeCount: Int = 0, ignoredLines: Int = 0, updatedAt: Date? = nil, isBusy: Bool = false, lastError: BlocklistError? = nil,
                refusesEverybody: Bool = false) {
        self.rangeCount = rangeCount
        self.ignoredLines = ignoredLines
        self.updatedAt = updatedAt
        self.isBusy = isBusy
        self.lastError = lastError
        self.refusesEverybody = refusesEverybody
    }
}

public enum BlocklistError: Error, Sendable, Equatable {
    case cannotRead, tooLarge, damaged, noRanges, tooManyRanges, invalidAddress, notReachable, cannotSave

    /// For the owner. Never contains the address of the list.
    public var message: String {
        switch self {
        case .cannotRead: "The blocklist could not be read."
        case .tooLarge: "The blocklist is too large."
        case .damaged: "The blocklist is damaged."
        case .noRanges: "There are no address ranges in this file."
        case .tooManyRanges: "The blocklist has more than 500,000 ranges."
        case .invalidAddress: "Enter an address that begins with http or https."
        case .notReachable: "The blocklist could not be downloaded."
        case .cannotSave: "The blocklist could not be saved."
        }
    }
}

/// Why "Add Peer…" or "Ban Peer" was refused.
public enum PeerCommandError: Error, Sendable, Equatable {
    /// Not an IP address with a port from 1 to 65535, or one that no peer can have. Names are not looked up.
    case invalidAddress
    /// The torrent is not running.
    case notActive
    /// A private torrent takes peers from its trackers only.
    case isPrivate
    /// On the blocklist, or the list cannot be read, so that nobody is let in.
    case isBlocked
    /// In `bannedPeers()`: let it in again first.
    case isBanned

    /// For an alert.
    public var message: String {
        switch self {
        case .invalidAddress: "Enter the IP address and the port of a peer."
        case .notActive: "The torrent is not active."
        case .isPrivate: "A private torrent gets its peers from its trackers only."
        case .isBlocked: "The blocklist does not allow this address."
        case .isBanned: "This peer is banned."
        }
    }
}

/// A peer that is not let in, until the owner lets it in again.
public struct BannedPeer: Sendable, Equatable, Identifiable {
    public enum Kind: Sendable, Equatable {
        /// "Ban Peer". Stored: it lasts.
        case owner
        /// It sent wrong data three times. Forgotten when MacDM quits.
        case badData
    }

    /// Without a port, except for peers on this Mac.
    public var address: String
    public var bannedAt: Date
    public var kind: Kind
    public var id: String { address }

    public init(address: String, bannedAt: Date, kind: Kind = .badData) {
        self.kind = kind
        self.address = address
        self.bannedAt = bannedAt
    }
}

extension Settings {
    /// What the proxy means for torrents as things are set now, in one sentence. nil: it is not used.
    /// `downloadProxyNote` says what it means for ordinary downloads.
    public var torrentProxyNote: String? {
        guard torrentUseProxy else { return nil }
        return switch ProxyAddress.kind(proxy) {
        case .socks:
            "Trackers and peers are reached through the proxy; µTP, DHT, UDP trackers, local discovery, port forwarding and incoming connections are off."
        case .http:
            "Only trackers on the web are reached through this proxy; peers see this Mac’s own address."
        case .system, .unusable: "No proxy is set that torrents could use, so torrents do not connect to anything."
        }
    }
}
