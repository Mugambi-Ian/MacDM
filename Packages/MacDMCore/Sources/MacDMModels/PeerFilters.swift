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
    /// The filter is on, but the stored list cannot be read: no peer is let in until that is put right.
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
    /// Not a new list but the one in use, which was read when MacDM or the filter started.
    case storedListUnreadable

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
        case .storedListUnreadable: "The stored blocklist could not be read."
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

/// A peer that sent wrong data three times, or that the owner banned. It stays out until MacDM quits or the owner lets it in.
public struct BannedPeer: Sendable, Equatable, Identifiable {
    /// Without a port, except for peers on this Mac.
    public var address: String
    public var bannedAt: Date
    public var id: String { address }

    public init(address: String, bannedAt: Date) {
        self.address = address
        self.bannedAt = bannedAt
    }
}

extension Settings {
    /// What the proxy means for torrents as things are set now, in one sentence. nil: it is not used.
    public var torrentProxyNote: String? {
        guard torrentUseProxy else { return nil }
        return switch URLComponents(string: proxy).flatMap({ $0.host?.isEmpty == false ? $0.scheme?.lowercased() : nil }) {
        case "socks5", "socks", "socks5h":
            "Trackers and peers are reached through the proxy; µTP, DHT, UDP trackers, local discovery, port forwarding and incoming connections are off."
        case "http", "https":
            "Only trackers on the web are reached through this proxy; peers see this Mac’s own address."
        default: "No proxy is set that torrents could use, so torrents do not connect to anything."
        }
    }
}
