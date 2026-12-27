import Foundation

/// How much uTP may have on its way (spec/13 section 14.3): grows while packets do not queue up
/// anywhere, and gives way as soon as they do.
struct LEDBAT: Sendable {
    /// The queueing delay aimed at, in microseconds.
    static let target = 100_000.0
    /// The most the window changes in one round trip, in bytes.
    static let gain = 3_000.0
    static let historyMinutes: Int64 = 13
    /// The current delay is the least of this many samples, so that one late packet says nothing.
    static let recentSamples = 3

    private(set) var window: Double
    private let maximum: Double
    /// Least delay of each minute. The clocks of two hosts drift, so old ones are forgotten.
    private var history: [(minute: Int64, delay: UInt32)] = []
    private var recent: [UInt32] = []
    private var lastLoss: Duration?

    init(window: Int, maximum: Int) {
        self.window = Double(window)
        self.maximum = Double(maximum)
    }

    /// The delays are differences of clocks that count from different moments and wrap around, so
    /// only their distance from each other means anything.
    private static func isLess(_ a: UInt32, _ b: UInt32) -> Bool { Int32(bitPattern: a &- b) < 0 }

    var baseDelay: UInt32? { history.map(\.delay).min(by: Self.isLess) }

    /// Microseconds spent in queues.
    var queueingDelay: Double? {
        guard let base = baseDelay, let current = recent.min(by: Self.isLess) else { return nil }
        return Double(max(0, Int32(bitPattern: current &- base)))
    }

    mutating func sample(_ delay: UInt32, now: Duration) {
        let minute = now.components.seconds / 60
        if let last = history.last, last.minute == minute {
            if Self.isLess(delay, last.delay) { history[history.count - 1].delay = delay }
        } else {
            history.append((minute, delay))
            history.removeAll { $0.minute <= minute - Self.historyMinutes }
        }
        recent.append(delay)
        if recent.count > Self.recentSamples { recent.removeFirst() }
    }

    /// `isLimiting`: the window was what kept more from being sent. Otherwise it does not grow.
    mutating func acknowledged(_ bytes: Int, isLimiting: Bool, packetSize: Int) {
        guard bytes > 0 else { return }
        let share = max(-1, (Self.target - (queueingDelay ?? 0)) / Self.target)
        guard share < 0 || isLimiting else { return }
        let change = Self.gain * share * min(1, Double(bytes) / window)
        window = min(max(window + change, Double(packetSize)), maximum)
    }

    /// True when the window was halved: at most once per round trip.
    @discardableResult
    mutating func lost(now: Duration, roundTrip: Duration, packetSize: Int) -> Bool {
        if let lastLoss, now - lastLoss < roundTrip { return false }
        lastLoss = now
        window = max(window / 2, Double(packetSize))
        return true
    }

    /// Nothing came back at all: start again with one packet.
    mutating func timedOut(now: Duration, packetSize: Int) {
        lastLoss = now
        window = Double(packetSize)
    }

    /// The window is never smaller than one packet.
    mutating func fit(packetSize: Int) { window = max(window, Double(packetSize)) }
}
