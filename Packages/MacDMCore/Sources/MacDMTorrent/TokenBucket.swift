import Foundation
import Synchronization

/// Something that slows transfers down. The app can hand in the HTTP engine's global bucket.
public protocol TransferLimiting: Sendable {
    /// Counts `bytes` as moved and returns how long to wait before moving more.
    func charge(_ bytes: Int) -> Duration
}

/// The token bucket of spec/01 section 7: 250 ms of burst, at least 64 KiB; a charge above what is
/// there is repaid by a longer delay.
final class TokenBucket: TransferLimiting {
    private struct State {
        /// Bytes per second; nil: no limit.
        var rate: Double?
        /// Negative while in debt.
        var tokens: Double = 0
        var updated: Duration
        var capacity: Double { max((rate ?? 0) / 4, 65_536) }

        mutating func refill(_ now: Duration) {
            if let rate { tokens = min(capacity, tokens + max(0, (now - updated).seconds) * rate) }
            updated = now
        }
    }

    private let state: Mutex<State>
    private let now: @Sendable () -> Duration

    init(rate: Int64? = nil, time: TimeSource) {
        now = time.now
        var state = State(rate: nil, updated: time.now())
        state.rate = Self.rate(rate)
        state.tokens = state.capacity
        self.state = Mutex(state)
    }

    private static func rate(_ value: Int64?) -> Double? { value.flatMap { $0 > 0 ? Double($0) : nil } }

    var isLimited: Bool { state.withLock { $0.rate != nil } }

    /// Zero or nil: no limit.
    func setRate(_ value: Int64?) {
        let now = now()
        state.withLock {
            $0.refill(now)
            // Without a limit there was nothing to repay.
            if $0.rate == nil { $0.tokens = 0 }
            $0.rate = Self.rate(value)
            $0.tokens = min($0.tokens, $0.capacity)
        }
    }

    func charge(_ bytes: Int) -> Duration {
        let now = now()
        return state.withLock {
            $0.refill(now)
            guard let rate = $0.rate else { return .zero }
            $0.tokens -= Double(max(0, bytes))
            return $0.tokens >= 0 ? .zero : .seconds(-$0.tokens / rate)
        }
    }
}

/// The limits of one torrent. Each is a parameter of the session, so that later settings per torrent
/// only change who fills them in.
struct SessionLimits: Sendable {
    var download: [any TransferLimiting]
    var upload: [any TransferLimiting]
    var maximumPeers: Int
    var uploadSlots: Int

    static func delay(_ buckets: [any TransferLimiting], _ bytes: Int) -> Duration {
        // Every bucket is charged; the slowest decides.
        buckets.reduce(.zero) { max($0, $1.charge(bytes)) }
    }
}
