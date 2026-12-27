import Foundation
import MacDMModels

/// A web server that has the torrent's files, as shown. Never more of its address than the host.
struct WebSeedValue: Identifiable, Equatable, Sendable {
    var id: Int
    var host: String
    var status: String
    var symbol: String
    var detail: String?
}

extension InspectorModel {
    func webSeedRows(_ job: Job, _ snapshot: TorrentProgress?) -> [WebSeedValue] {
        guard let snapshot else {
            return (job.torrent?.webSeeds ?? []).enumerated().map { index, address in
                WebSeedValue(id: index, host: TrackerValue.host(of: address), status: String(localized: "Not active"), symbol: "minus.circle")
            }
        }
        return snapshot.webSeeds.enumerated().map { index, seed in
            var value = WebSeedValue(id: index, host: seed.host, status: "", symbol: "")
            switch seed.status {
            case .idle: (value.status, value.symbol) = (String(localized: "Not needed now"), "circle")
            case .downloading:
                value.status = String(localized: "Downloading, \(Format.speed(seed.bytesPerSecond))")
                value.symbol = "arrow.down.circle.fill"
            case .waiting(let reason):
                (value.status, value.symbol, value.detail) = (String(localized: "Waiting to try again"), "clock", reason)
            case .dropped(let reason):
                (value.status, value.symbol, value.detail) = (String(localized: "Not used any more"), "exclamationmark.circle.fill", reason)
            }
            if seed.downloadedBytes > 0 {
                value.detail = [value.detail, String(localized: "\(Format.bytes(seed.downloadedBytes)) downloaded")]
                    .compactMap(\.self).joined(separator: ". ")
            }
            return value
        }
    }
}
