import Foundation
import MacDMModels
import MacDMTorrent

/// Whom the torrent client may contact. Peers, trackers, the DHT and the router see this Mac's address,
/// so only the owner's own app may reach them: a development or test run knows this Mac only.
enum TorrentAccess: Equatable, Sendable {
    case thisMacOnly, internet

    /// `internet` only in a release build that was started normally: no other data folder, no test,
    /// system hooks not switched off.
    static func decide(environment: [String: String] = ProcessInfo.processInfo.environment,
                       isDebugBuild: Bool = isDebugBuild) -> TorrentAccess {
        let isDevelopment = isDebugBuild || SystemHooks.isDisabled(environment)
            || environment.keys.contains { $0.hasPrefix("XCTest") }
            || environment[AppPaths.dataDirectoryVariable]?.isEmpty == false
            || environment[AppPaths.hyperDMDirectoryVariable]?.isEmpty == false
            || environment[AppPaths.importHomeVariable]?.isEmpty == false
        return isDevelopment ? .thisMacOnly : .internet
    }

    static var isDebugBuild: Bool {
        #if DEBUG
        true
        #else
        false
        #endif
    }

    /// The only place that names the live policy, and debug builds do not contain it. Without it the
    /// client also has no DHT routers and asks no router to forward a port.
    var policy: NetworkPolicy {
        #if DEBUG
        .loopback(allowsHost: Self.isThisMac)
        #else
        switch self {
        case .thisMacOnly: .loopback(allowsHost: Self.isThisMac)
        case .internet: .live
        }
        #endif
    }

    /// Address literals and `localhost`; no name is looked up.
    static func isThisMac(_ host: String) -> Bool {
        let host = host.lowercased()
        if ["localhost", "::1", "[::1]"].contains(host) { return true }
        let parts = host.split(separator: ".", omittingEmptySubsequences: false)
        return parts.count == 4 && parts[0] == "127" && parts.allSatisfy { UInt8($0) != nil }
    }
}
