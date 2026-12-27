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

/// The real server. The app starts and stops it through here only, at launch and at quit too.
actor CaptureServerControl: CaptureControlling {
    private let server: CaptureServer
    /// The port last asked for; nil when it is meant to be off.
    private var wanted: Int?
    private var problem: CaptureProblem?
    private var watcher: Task<Void, Never>?
    private var lastReopened: ContinuousClock.Instant?
    /// A listener that fails again within this time stays closed.
    private static let reopenInterval = Duration.seconds(60)

    init(server: CaptureServer) { self.server = server }

    deinit { watcher?.cancel() }

    func status() async -> CaptureListenerStatus {
        CaptureListenerStatus(port: await server.listeningPort(), problem: problem, lastSeen: await server.lastSeen())
    }

    func apply(enabled: Bool, port: Int) async -> CaptureProblem? {
        guard enabled else {
            wanted = nil
            problem = nil
            await server.stop()
            return nil
        }
        await watchForFailure()
        let previous = wanted
        wanted = port
        do {
            _ = try await server.start(port: port)
            problem = nil
        } catch CaptureServerError.portInUse {
            problem = .portInUse(port)
            // The old listener, if there is one, still runs.
            if let previous, await server.listeningPort() != nil { wanted = previous }
        } catch {
            problem = .failed
        }
        return problem
    }

    /// A listener can stop working long after it started. It is opened again; if that fails too, or
    /// does not last, `status()` has no port and says why.
    private func watchForFailure() async {
        guard watcher == nil else { return }
        let failures = await server.listenerFailures()
        watcher = Task { [weak self] in
            for await _ in failures { await self?.reopen() }
        }
    }

    private func reopen() async {
        guard let wanted else { return }
        let now = ContinuousClock.now
        if let lastReopened, now - lastReopened < Self.reopenInterval {
            problem = .failed
            return
        }
        lastReopened = now
        _ = await apply(enabled: true, port: wanted)
    }

    func token() async throws -> String { try await server.token() }
    func regenerateToken() async throws -> String { try await server.regenerateToken() }
}

/// Where Settings finds the server. The app sets `control` once, at start-up.
@MainActor
enum CaptureSettingsServices {
    static var control: any CaptureControlling = UnavailableCapture()
}
