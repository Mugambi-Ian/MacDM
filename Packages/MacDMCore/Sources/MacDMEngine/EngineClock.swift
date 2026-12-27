import Foundation

/// The injected clock with its instants reduced to "time since this value was made", so that the
/// rest of the engine can compare and store times without being generic.
struct EngineClock: Sendable {
    let elapsed: @Sendable () -> Duration
    let sleep: @Sendable (Duration) async throws -> Void

    init(_ clock: any Clock<Duration>) { self = Self.open(clock) }

    private init(elapsed: @escaping @Sendable () -> Duration, sleep: @escaping @Sendable (Duration) async throws -> Void) {
        self.elapsed = elapsed
        self.sleep = sleep
    }

    private static func open<C: Clock>(_ clock: C) -> EngineClock where C.Duration == Duration {
        let origin = clock.now
        return EngineClock(elapsed: { origin.duration(to: clock.now) },
                           sleep: { try await clock.sleep(until: clock.now.advanced(by: $0), tolerance: nil) })
    }
}

extension Duration {
    var seconds: Double { Double(components.seconds) + Double(components.attoseconds) / 1e18 }
}
