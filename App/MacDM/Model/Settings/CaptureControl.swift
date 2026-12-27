import Foundation
import MacDMCapture
import MacDMModels

/// Why the capture server is not doing what the settings ask.
enum CaptureProblem: Equatable, Sendable {
    case portInUse(Int)
    case failed
    /// This build has no server to talk to.
    case unavailable
}

struct CaptureListenerStatus: Equatable, Sendable {
    /// nil: not listening.
    var port: Int?
    /// Why the last start failed.
    var problem: CaptureProblem?
    /// Last authenticated request per browser name, since the app started.
    var lastSeen: [String: Date] = [:]
}

/// What the Capture tab needs from the server.
protocol CaptureControlling: Sendable {
    func status() async -> CaptureListenerStatus
    /// Starts, moves, or stops the listener. A port that is taken leaves the old listener running.
    func apply(enabled: Bool, port: Int) async -> CaptureProblem?
    /// Never log it or write it to the settings.
    func token() async throws -> String
    func regenerateToken() async throws -> String
}

struct UnavailableCapture: CaptureControlling {
    struct Unavailable: Error {}
    func status() async -> CaptureListenerStatus { CaptureListenerStatus(problem: .unavailable) }
    func apply(enabled: Bool, port: Int) async -> CaptureProblem? { .unavailable }
    func token() async throws -> String { throw Unavailable() }
    func regenerateToken() async throws -> String { throw Unavailable() }
}

/// The real server. `CaptureServer` does not say whether it is listening, so the app must start and
/// stop it through here, at launch too.
actor CaptureServerControl: CaptureControlling {
    private let server: CaptureServer
    private var port: Int?
    private var problem: CaptureProblem?

    init(server: CaptureServer) { self.server = server }

    func status() async -> CaptureListenerStatus {
        CaptureListenerStatus(port: port, problem: problem, lastSeen: await server.lastSeen())
    }

    func apply(enabled: Bool, port wanted: Int) async -> CaptureProblem? {
        guard enabled else {
            await server.stop()
            port = nil
            problem = nil
            return nil
        }
        do {
            port = try await server.start(port: wanted)
            problem = nil
        } catch CaptureServerError.portInUse {
            problem = .portInUse(wanted)
        } catch {
            problem = .failed
        }
        return problem
    }

    func token() async throws -> String { try await server.token() }
    func regenerateToken() async throws -> String { try await server.regenerateToken() }
}

/// Where Settings finds the server. The app sets `control` once, at start-up.
@MainActor
enum CaptureSettingsServices {
    static var control: any CaptureControlling = UnavailableCapture()
}
