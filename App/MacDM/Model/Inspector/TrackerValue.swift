import Foundation
import MacDMModels

/// A row of the trackers table, as shown: a row is written only when what it says changes.
struct TrackerValue: Equatable, Sendable {
    enum Kind: Equatable, Sendable { case tracker, dht, exchange }
    enum State: Equatable, Sendable { case inactive, off, notContacted, announcing, working, failed }

    var kind = Kind.tracker
    /// From 1; nil for DHT and peer exchange.
    var tier: Int?
    var host: String
    var state: State
    var lastAnnounce = Format.none
    var nextAnnounce = Format.none
    var seeds: Int?
    var leechers: Int?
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
        }
    }

    var symbol: String {
        switch state {
        case .inactive, .off: "minus.circle"
        case .notContacted: "circle"
        case .announcing: "arrow.triangle.2.circlepath"
        case .working: "checkmark.circle.fill"
        case .failed: "exclamationmark.circle.fill"
        }
    }

    /// Never more than the host, which is all the snapshot carries either.
    static func rows(job: Job, snapshot: TorrentProgress?, dhtEnabled: Bool, exchangeEnabled: Bool)
        -> [(id: String, value: TrackerValue)] {
        var rows: [(id: String, value: TrackerValue)] = []
        var inTier: [Int: Int] = [:]
        func add(_ value: TrackerValue, tier: Int) {
            let position = inTier[tier, default: 0]
            inTier[tier] = position + 1
            rows.append(("\(tier)/\(position)/\(value.host)", value))
        }
        if let snapshot {
            for tracker in snapshot.trackers {
                var value = TrackerValue(tier: tracker.tier + 1, host: tracker.host, state: .working)
                switch tracker.status {
                case .notContacted: value.state = .notContacted
                case .announcing: value.state = .announcing
                case .working: value.state = .working
                case .failed(let reason):
                    value.state = .failed
                    value.error = reason
                }
                value.lastAnnounce = tracker.lastAnnounce.map { String(localized: "\(Format.timeLeft($0)) ago") } ?? Format.none
                value.nextAnnounce = tracker.nextAnnounce.map(Format.timeLeft) ?? Format.none
                value.seeds = tracker.seeds
                value.leechers = tracker.leechers
                value.peers = tracker.peersReturned
                add(value, tier: tracker.tier)
            }
        } else {
            for (tier, addresses) in (job.torrent?.trackers ?? []).enumerated() {
                for address in addresses {
                    let host = URL(string: address)?.host() ?? String(localized: "Unreadable address")
                    add(TrackerValue(tier: tier + 1, host: host, state: .inactive), tier: tier)
                }
            }
        }
        // A private torrent finds peers through its trackers only.
        if job.torrent?.isPrivate == false {
            func source(_ kind: Kind, _ name: String, enabled: Bool, connected: Int?) -> TrackerValue {
                TrackerValue(kind: kind, host: name, state: !enabled ? .off : connected == nil ? .inactive : .working,
                             peers: enabled ? connected : nil)
            }
            rows.append(("dht", source(.dht, String(localized: "DHT"), enabled: dhtEnabled, connected: snapshot?.peersFromDHT)))
            rows.append(("exchange", source(.exchange, String(localized: "Peer exchange"), enabled: exchangeEnabled,
                                            connected: snapshot?.peersFromExchange)))
        }
        return rows
    }
}
