import Foundation
import MacDMModels

/// The loopback HTTP API used by the browser extension (spec/07 sections 2 and 3).
public actor CaptureServer {
    public init(paths: AppPaths, handler: any CaptureHandling, clock: any Clock<Duration> = ContinuousClock()) { fatalError("WP12") }

    /// Listens on loopback only and returns the port in use. Port 0 picks a free one. If the port is
    /// taken this throws and any listener already running stays up.
    @discardableResult
    public func start(port: Int) async throws -> Int { fatalError("WP12") }
    public func stop() async { fatalError("WP12") }

    /// The pairing token, created on first use. Never log it.
    public func token() async throws -> String { fatalError("WP12") }
    /// The old token stops working at once.
    @discardableResult
    public func regenerateToken() async throws -> String { fatalError("WP12") }

    /// Last authenticated request per browser name.
    public func lastSeen() async -> [String: Date] { fatalError("WP12") }
}

public enum CaptureServerError: Error, Sendable, Equatable {
    case portInUse(Int)
    case listenerFailed(String)
    case tokenUnavailable
}
