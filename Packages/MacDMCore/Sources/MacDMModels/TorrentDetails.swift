import Foundation

// What the torrent inspector shows beyond the counters, the owner's tracker list, and how the torrent
// client fetches from web seeds (spec/13 section 20).

extension TorrentProgress {
    /// Which pieces are here, on their way, and to be had from peers.
    public struct PieceMap: Sendable, Equatable {
        public struct Started: Sendable, Equatable {
            public var piece: Int
            /// Not verified yet.
            public var received: Int
            public var size: Int
            public init(piece: Int, received: Int, size: Int) {
                self.piece = piece
                self.received = received
                self.size = size
            }
        }

        /// Of `started`, the ones that have been under way longest.
        public static let maximumStarted = 500
        public static let maximumAvailability = 2_000

        public var pieceCount: Int
        /// One bit per piece, the first piece in the highest bit of the first byte. Exact at any size.
        public var verified: Data
        /// Oldest first, at most `maximumStarted`.
        public var started: [Started]
        /// How many connected peers have a piece: the lowest number in each group of `availabilityGroup`
        /// pieces. At most `maximumAvailability` entries.
        public var availability: [Int]
        /// 1 unless there are more pieces than entries.
        public var availabilityGroup: Int

        public init(pieceCount: Int, verified: Data, started: [Started] = [], availability: [Int] = [], availabilityGroup: Int = 1) {
            self.pieceCount = pieceCount
            self.verified = verified
            self.started = started
            self.availability = availability
            self.availabilityGroup = availabilityGroup
        }

        public func isVerified(_ piece: Int) -> Bool {
            guard piece >= 0, piece < pieceCount, piece / 8 < verified.count else { return false }
            return verified[verified.startIndex + piece / 8] & (0x80 >> UInt8(piece % 8)) != 0
        }
    }

    public struct WebSeedRow: Sendable, Equatable {
        public enum Status: Sendable, Equatable {
            /// Not needed at the moment.
            case idle
            case downloading
            /// Tried again after a pause.
            case waiting(String)
            /// Not used any more until the torrent is started again.
            case dropped(String)
        }
        /// Never the full address.
        public var host: String
        public var status: Status
        public var connections: Int
        public var bytesPerSecond: Double
        public var downloadedBytes: Int64
        public init(host: String, status: Status, connections: Int = 0, bytesPerSecond: Double = 0, downloadedBytes: Int64 = 0) {
            self.host = host
            self.status = status
            self.connections = connections
            self.bytesPerSecond = bytesPerSecond
            self.downloadedBytes = downloadedBytes
        }
    }
}

// MARK: - The owner's tracker list

public enum TrackerListError: Error, Sendable, Equatable {
    /// The trackers of a private torrent are what keeps it private.
    case isPrivate
    /// More than `TorrentState.maximumTrackers`, or an address too long.
    case tooMany
    /// Not an `http`, `https` or `udp` address. The text is what was entered, which can hold a passkey.
    case notATracker(String)
    /// The torrent is not running: change `Job.torrent` with `TorrentState.setTrackers`.
    case notActive

    public var message: String {
        switch self {
        case .isPrivate: "The trackers of a private torrent can’t be changed."
        case .tooMany: "That is too many trackers."
        case .notATracker: "A tracker address starts with http, https or udp."
        case .notActive: "The torrent is not active."
        }
    }
}

extension TorrentState {
    public static let maximumTrackers = 100
    public static let maximumTrackerLength = 2_048

    /// Replaces the whole list, in tiers, best first: this is how trackers are added, removed and
    /// reordered. Repeated addresses and empty tiers are left out. An empty list is allowed.
    public mutating func setTrackers(_ tiers: [[String]]) throws(TrackerListError) {
        guard !isPrivate else { throw .isPrivate }
        let (known, own) = (Set(trackers.joined()), Set(ownTrackers))
        trackers = try Self.checkedTrackers(tiers)
        ownTrackers = trackers.joined().filter { own.contains($0) || !known.contains($0) }
        hasEditedTrackers = true
    }

    public static func checkedTrackers(_ tiers: [[String]]) throws(TrackerListError) -> [[String]] {
        var seen: Set<String> = []
        var result: [[String]] = []
        for tier in tiers {
            var clean: [String] = []
            for entry in tier {
                let address = entry.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !address.isEmpty else { continue }
                guard address.utf8.count <= maximumTrackerLength else { throw .tooMany }
                guard let parts = URLComponents(string: address), let scheme = parts.scheme?.lowercased(),
                      ["http", "https", "udp"].contains(scheme), let host = parts.host, !host.isEmpty,
                      scheme != "udp" || parts.port != nil
                else { throw .notATracker(address) }
                if seen.insert(address).inserted { clean.append(address) }
            }
            if !clean.isEmpty { result.append(clean) }
        }
        guard seen.count <= maximumTrackers else { throw .tooMany }
        return result
    }
}

// MARK: - Web seeds

/// Fetches parts of files over HTTP for web seeds (BEP 19). The torrent client says what to fetch and
/// checks every byte against the torrent; speed limits are its business too.
public protocol WebSeedFetching: Sendable {
    /// One connection, used for one request at a time and closed at the end.
    func makeConnection() -> any WebSeedConnection
}

public protocol WebSeedConnection: Sendable {
    /// All bytes of `range`, or an error. Ends early with `.stopped` when the task is cancelled.
    func fetch(_ url: URL, range: Range<Int64>) async throws(WebSeedFailure) -> WebSeedReply
    func close()
}

public struct WebSeedReply: Sendable {
    public var data: Data
    /// Size of the whole file, as the server told it.
    public var total: Int64?
    /// After redirects.
    public var url: URL
    public init(data: Data, total: Int64?, url: URL) {
        self.data = data
        self.total = total
        self.url = url
    }
}

public enum WebSeedFailure: Error, Sendable, Equatable {
    case stopped
    /// Worth another try later. The text is for the owner and does not contain the address.
    case temporary(String)
    /// The server wants fewer connections.
    case busy(retryAfter: Duration?)
    /// No use asking again: no ranges, another length, no such file. The text is for the owner and
    /// does not contain the address.
    case unusable(String)
}
