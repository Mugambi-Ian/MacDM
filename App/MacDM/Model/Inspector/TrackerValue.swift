import Foundation
import MacDMModels

/// A row of the trackers table, as shown: a row is written only when what it says changes.
struct TrackerValue: Equatable, Sendable {
    enum Kind: Equatable, Sendable { case tracker, dht, exchange, local }
    enum State: Equatable, Sendable { case inactive, off, notContacted, announcing, working, failed, refused }

    var kind = Kind.tracker
    /// From 1; nil for what is not a tracker.
    var tier: Int?
    /// Within its tier, from 0.
    var position: Int?
    var host: String
    var state: State
    var lastAnnounce = Format.none
    var nextAnnounce = Format.none
    var seeds: Int?
    var leechers: Int?
    /// How often the torrent was downloaded, as told by the tracker.
    var completed: Int?
    var peers: Int?
    var error = ""

    var status: String {
        switch state {
        case .inactive: String(localized: "Not active")
        case .off: String(localized: "Off")
        case .notContacted: String(localized: "Not contacted yet")
        case .announcing: String(localized: "Asking…")
        case .working: String(localized: "Working")
        case .failed: String(localized: "Failed")
        case .refused: String(localized: "Not asked")
        }
    }

    var symbol: String {
        switch state {
        case .inactive, .off, .refused: "minus.circle"
        case .notContacted: "circle"
        case .announcing: "arrow.triangle.2.circlepath"
        case .working: "checkmark.circle.fill"
        case .failed: "exclamationmark.circle.fill"
        }
    }

    /// What the client says of a tracker that it never contacts. Its status is the same as that of a failure.
    static let refusal = "Not contacted: it is on this Mac or the local network, and the torrent came from elsewhere."

    /// Never more than the host, which is all the snapshot carries either.
    static func rows(job: Job, snapshot: TorrentProgress?, settings: Settings)
        -> [(id: String, value: TrackerValue)] {
        var rows: [(id: String, value: TrackerValue)] = []
        var inTier: [Int: Int] = [:]
        func add(_ value: TrackerValue, tier: Int) {
            let position = inTier[tier, default: 0]
            inTier[tier] = position + 1
            var value = value
            value.position = position
            rows.append((rowID(tier: tier, position: position, host: value.host), value))
        }
        if let snapshot {
            for tracker in snapshot.trackers {
                var value = TrackerValue(tier: tracker.tier + 1, host: tracker.host, state: .working)
                switch tracker.status {
                case .notContacted: value.state = .notContacted
                case .announcing: value.state = .announcing
                case .working: value.state = .working
                case .failed(let reason):
                    value.state = reason == refusal ? .refused : .failed
                    value.error = reason
                }
                value.lastAnnounce = tracker.lastAnnounce.map { String(localized: "\(Format.compact($0)) ago") } ?? Format.none
                value.nextAnnounce = tracker.nextAnnounce.map(Format.compact) ?? Format.none
                value.seeds = tracker.seeds
                value.leechers = tracker.leechers
                value.completed = tracker.completed
                value.peers = tracker.peersReturned
                add(value, tier: tracker.tier)
            }
        } else {
            for (tier, addresses) in (job.torrent?.trackers ?? []).enumerated() {
                for address in addresses {
                    add(TrackerValue(tier: tier + 1, host: host(of: address), state: .inactive), tier: tier)
                }
            }
        }
        // A private torrent finds peers through its trackers only.
        if job.torrent?.isPrivate == false {
            func source(_ kind: Kind, _ name: String, enabled: Bool, connected: Int?) -> TrackerValue {
                TrackerValue(kind: kind, host: name, state: !enabled ? .off : connected == nil ? .inactive : .working,
                             peers: enabled ? connected : nil)
            }
            rows.append(("dht", source(.dht, String(localized: "DHT"), enabled: settings.torrentDHTEnabled, connected: snapshot?.peersFromDHT)))
            rows.append(("exchange", source(.exchange, String(localized: "Peer exchange"), enabled: settings.torrentPEXEnabled,
                                            connected: snapshot?.peersFromExchange)))
            rows.append(("local", source(.local, String(localized: "Local discovery"), enabled: settings.torrentLSDEnabled,
                                         connected: snapshot?.peersFromLocalDiscovery)))
        }
        return rows
    }

    /// `tier` from 0.
    static func rowID(tier: Int, position: Int, host: String) -> String { "\(tier)/\(position)/\(host)" }

    /// As the torrent client has it, so that a row can be matched with its address.
    static func host(of address: String) -> String {
        guard let host = URLComponents(string: address)?.host, !host.isEmpty else { return String(localized: "Unreadable address") }
        return host
    }
}
