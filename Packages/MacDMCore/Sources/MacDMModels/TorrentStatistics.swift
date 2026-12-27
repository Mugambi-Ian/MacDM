import Foundation

/// What all torrents together have done (spec/13 section 20.17).
public struct TorrentStatistics: Sendable, Equatable {
    public struct Totals: Codable, Sendable, Equatable {
        /// Content only, as it came in: parts that had to be fetched twice count twice.
        public var downloadedBytes: Int64 = 0
        public var uploadedBytes: Int64 = 0
        /// Time in which at least one torrent was active.
        public var activeSeconds: Double = 0
        public var added: Int = 0
        /// Downloads that came to their end. Torrents made on this Mac do not count.
        public var completed: Int = 0

        public init() {}

        /// nil until something was downloaded.
        public var ratio: Double? { downloadedBytes > 0 ? Double(uploadedBytes) / Double(downloadedBytes) : nil }
    }

    /// Since MacDM was opened.
    public var session = Totals()
    public var allTime = Totals()
    /// When `allTime` began.
    public var since: Date

    public init(since: Date) { self.since = since }
}
