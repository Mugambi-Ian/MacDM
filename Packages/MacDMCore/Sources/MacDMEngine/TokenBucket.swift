import Foundation
import os

/// Speed limit (spec/01 section 7). Bytes are charged after they were written; the charge may
/// overdraw the bucket, and the connection then waits until its debt is repaid.
///
/// `@unchecked Sendable`: `state` is protected by its own `OSAllocatedUnfairLock`.
final class TokenBucket: @unchecked Sendable {
    /// The bucket's "charged" total right after a charge. It is paid once "credited" reaches it.
    typealias Ticket = Double

    private struct State {
        var rate: Double?
        var charged = 0.0
        var credited = 0.0
        var updatedAt: Duration

        var capacity: Double { max((rate ?? 0) / 4, 64 * 1024) }

        mutating func refill(_ now: Duration) {
            guard let rate, now > updatedAt else { return }
            credited = min(credited + (now - updatedAt).seconds * rate, charged + capacity)
            updatedAt = now
        }
    }

    private let state: OSAllocatedUnfairLock<State>
    private let now: @Sendable () -> Duration

    /// `rate` is bytes per second; nil: no limit.
    init(rate: Int64?, now: @escaping @Sendable () -> Duration) {
        self.now = now
        state = OSAllocatedUnfairLock(initialState: State(rate: Self.usable(rate), updatedAt: now()))
    }

    var isLimited: Bool { state.withLock { $0.rate != nil } }

    /// Outstanding debt carries over at the new rate.
    func setRate(_ rate: Int64?) {
        let time = now()
        state.withLock { state in
            state.refill(time)
            state.updatedAt = time
            state.rate = Self.usable(rate)
            // Without a limit nothing is owed.
            if state.rate == nil { state.credited = state.charged }
        }
    }

    /// nil when there is no limit.
    func charge(_ count: Int) -> Ticket? {
        let time = now()
        return state.withLock { state in
            guard state.rate != nil else { return nil }
            state.refill(time)
            state.charged += Double(count)
            return state.charged
        }
    }

    /// Time until `ticket` is paid at the present rate; zero when it is.
    func delay(for ticket: Ticket) -> Duration {
        let time = now()
        return state.withLock { state in
            state.refill(time)
            guard let rate = state.rate else { return .zero }
            let owed = ticket - state.credited
            return owed > 0.5 ? .seconds(owed / rate) : .zero
        }
    }

    private static func usable(_ rate: Int64?) -> Double? { rate.flatMap { $0 > 0 ? Double($0) : nil } }
}
