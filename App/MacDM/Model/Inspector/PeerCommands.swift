import Foundation
import MacDMModels
import Network

/// What is typed into "Add Peer…". The torrent client has the last word on it.
struct PeerEntry: Equatable {
    var address = "" {
        didSet {
            // A whole "203.0.113.7:6881" was pasted.
            guard port.isEmpty, let (host, number) = Self.split(address), Self.isAddress(host) else { return }
            (address, port) = (host, String(number))
        }
    }
    var port = ""

    private var trimmed: String { address.trimmingCharacters(in: .whitespacesAndNewlines) }

    var value: (address: String, port: Int)? {
        guard Self.isAddress(trimmed), let port = Int(port.trimmingCharacters(in: .whitespaces)), (1...65_535).contains(port) else { return nil }
        return (trimmed, port)
    }

    /// Said while typing; nothing about a field that is still empty.
    var problem: String? {
        if !trimmed.isEmpty, !Self.isAddress(trimmed) {
            return String(localized: "Enter an IP address, such as 203.0.113.7 or 2001:db8::7. Names are not looked up.")
        }
        if !port.isEmpty, Int(port.trimmingCharacters(in: .whitespaces)).map((1...65_535).contains) != true {
            return String(localized: "Enter a port from 1 to 65535.")
        }
        return nil
    }

    static func isAddress(_ text: String) -> Bool {
        var text = text
        if text.hasPrefix("["), text.hasSuffix("]") { text = String(text.dropFirst().dropLast()) }
        guard text.count <= 45, !text.contains("%") else { return false }
        if text.contains(":") { return IPv6Address(text) != nil }
        // Fewer parts would be read as something else than what was meant.
        return text.split(separator: ".", omittingEmptySubsequences: false).count == 4 && IPv4Address(text) != nil
    }

    /// "203.0.113.7:6881" or "[2001:db8::7]:6881", as peers are listed.
    static func split(_ text: String) -> (host: String, port: Int)? {
        guard let colon = text.lastIndex(of: ":"), let port = Int(text[text.index(after: colon)...]) else { return nil }
        let host = text[..<colon]
        if host.hasPrefix("["), host.hasSuffix("]") { return (String(host.dropFirst().dropLast()), port) }
        return host.contains(":") ? nil : (String(host), port)
    }
}

/// Waits for "Ban" to be confirmed.
struct PeerBan: Equatable {
    var peers: [String]
    /// The ports of one address are the same peer.
    var hosts: [String]

    init?(_ peers: [String]) {
        let hosts = peers.compactMap { PeerEntry.split($0)?.host }
        guard !hosts.isEmpty else { return nil }
        self.peers = peers
        self.hosts = Array(Set(hosts)).sorted()
    }

    var title: String {
        hosts.count == 1 ? String(localized: "Ban \(hosts[0])?") : String(localized: "Ban \(hosts.count) peers?")
    }
}

extension InspectorModel {
    /// Why "Add Peer…" is not available. nil: it is.
    var addPeerRefusal: String? {
        guard let torrent = job?.torrent else { return PeerCommandError.notActive.message }
        if torrent.isPrivate { return PeerCommandError.isPrivate.message }
        return canReannounce ? nil : PeerCommandError.notActive.message
    }

    /// Returns whether it was added; `peerProblem` says why not.
    func addPeer(_ entry: PeerEntry) async -> Bool {
        guard let id = shown, let (address, port) = entry.value else {
            peerProblem = PeerCommandError.invalidAddress.message
            return false
        }
        do {
            try await app.queue.addPeer(id, address, port: port)
            peerProblem = nil
            return true
        } catch {
            peerProblem = error == .isBanned
                ? error.message + " " + String(localized: "Unban it in Settings > Torrents > Banned Peers first.") : error.message
            return false
        }
    }

    func askToBan(_ ids: Set<String>) {
        peerBan = PeerBan(peers.rows.filter { ids.contains($0.id) }.map(\.value.address))
    }

    func confirmBan(_ ban: PeerBan) async {
        peerBan = nil
        for peer in ban.peers {
            guard let (host, port) = PeerEntry.split(peer) else { continue }
            do {
                try await app.queue.banPeer(host, port: port)
            } catch {
                app.alert = AppAlert(title: String(localized: "\(host) could not be banned"), detail: error.message)
            }
        }
        await refresh()
    }
}
