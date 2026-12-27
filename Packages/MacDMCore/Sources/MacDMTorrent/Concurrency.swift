import Foundation

/// An actor that runs on its own serial queue. Work posted from callbacks runs in the order it was
/// posted, which `Task` does not promise.
protocol QueueActor: Actor {
    nonisolated var queue: DispatchSerialQueue { get }
}

extension QueueActor {
    /// Runs `body` on this actor later, after everything posted before it.
    nonisolated func post(_ body: @escaping @Sendable (isolated Self) -> Void) {
        queue.async { self.assumeIsolated { body($0) } }
    }
}

/// The injected clock as two functions. `now` counts from when this value was made.
struct TimeSource: Sendable {
    let now: @Sendable () -> Duration
    let sleep: @Sendable (Duration) async throws -> Void
    /// Until `now` has this value, however late the sleep begins.
    let sleepUntil: @Sendable (Duration) async throws -> Void

    static func make(_ clock: some Clock<Duration>) -> TimeSource {
        let start = clock.now
        return TimeSource(now: { start.duration(to: clock.now) }, sleep: { try await clock.sleep(for: $0) },
                          sleepUntil: { try await clock.sleep(until: start.advanced(by: $0), tolerance: nil) })
    }

    /// Runs `operation`, but waits no longer than `limit`. The operation is cancelled then, and it
    /// must end when cancelled.
    func limit(_ limit: Duration, _ operation: @escaping @Sendable () async -> Void) async {
        await withTaskGroup(of: Void.self) { group in
            group.addTask { await operation() }
            group.addTask { try? await sleep(limit) }
            await group.next()
            group.cancelAll()
        }
    }
}

extension Duration {
    var seconds: Double { Double(components.seconds) + Double(components.attoseconds) / 1e18 }
}

/// Average rate with a 3 second time constant.
struct RateMeter: Sendable {
    private var pending: Int64 = 0
    private var last: Duration?
    private(set) var bytesPerSecond: Double = 0

    mutating func add(_ bytes: Int) { pending += Int64(bytes) }

    mutating func update(now: Duration) {
        guard let last else {
            self.last = now
            return
        }
        let elapsed = (now - last).seconds
        guard elapsed >= 0.2 else { return }
        let weight = 1 - exp(-elapsed / 3)
        bytesPerSecond += (Double(pending) / elapsed - bytesPerSecond) * weight
        if bytesPerSecond < 1 { bytesPerSecond = 0 }
        pending = 0
        self.last = now
    }
}
