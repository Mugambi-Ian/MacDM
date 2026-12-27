import Foundation
import MacDMModels

/// Decides how many connections a job should have (spec/01 section 6). A pure value; times are
/// passed in. What a particular host refuses is in `HostLimit`.
struct AdaptiveController: Sendable {
    static let window: Duration = .seconds(3)
    static let hold: Duration = .seconds(60)
    static let maximumHolds = 3
    static let requiredGain = 1.05

    private enum Phase: Sendable, Equatable {
        case climbing
        case holding(until: Duration)
        case settled
    }

    private(set) var policy: ConnectionPolicy
    private(set) var target: Int
    private var phase = Phase.climbing
    private var misses = 0
    private var holds = 0
    /// The step whose effect the present window measures.
    private var step: (added: Int, before: Double)?
    private(set) var best: (connections: Int, bytesPerSecond: Double)?

    private var windowStart: Duration
    private var windowBytes: Int64 = 0
    private var samples = 0
    private var limitedSamples = 0

    init(policy: ConnectionPolicy, start: Int, now: Duration) {
        self.policy = policy
        windowStart = now
        switch policy {
        case .adaptive: target = min(max(start, 1), policy.maximum)
        case .fixed: target = policy.maximum
        }
    }

    private var isAdaptive: Bool { if case .adaptive = policy { true } else { false } }

    mutating func setPolicy(_ new: ConnectionPolicy, now: Duration) {
        guard new != policy else { return }
        policy = new
        if case .fixed = new { target = new.maximum } else { target = min(target, new.maximum) }
        step = nil
        restartWindow(now)
    }

    /// A host refused connections; carry on from what works.
    mutating func refused(allowed: Int, now: Duration) {
        guard isAdaptive else { return }
        target = max(1, min(target, allowed))
        step = nil
        misses = 0
        restartWindow(now)
    }

    /// Call every 250 ms. `open` is the number of connections; `ceiling` is what the hosts allow.
    mutating func sample(bytes: Int64, limited: Bool, open: Int, ceiling: Int, now: Duration) {
        windowBytes += bytes
        samples += 1
        if limited { limitedSamples += 1 }
        guard now - windowStart >= Self.window else { return }
        let speed = Double(windowBytes) / (now - windowStart).seconds
        let wasLimited = limitedSamples * 5 > samples
        restartWindow(now)
        // A capped window says nothing about the server.
        guard !wasLimited else { return }
        if open > 0, speed > (best?.bytesPerSecond ?? 0) { best = (open, speed) }
        guard isAdaptive else { return }
        decide(speed: speed, open: open, ceiling: min(ceiling, policy.maximum), now: now)
    }

    private mutating func decide(speed: Double, open: Int, ceiling: Int, now: Duration) {
        switch phase {
        case .settled: return
        case .holding(let until):
            guard now >= until else { return }
            phase = .climbing
            // One more try: a single miss is enough to hold again.
            misses = 1
        case .climbing:
            // Not every connection has work, so the step cannot be judged.
            guard open >= target else { return }
            if let step {
                misses = speed >= step.before * Self.requiredGain ? 0 : misses + 1
                self.step = nil
                if misses >= 2 {
                    target = max(1, target - step.added)
                    misses = 0
                    holds += 1
                    phase = holds >= Self.maximumHolds ? .settled : .holding(until: now + Self.hold)
                    return
                }
            }
        }
        let added = min(target < 8 ? 4 : 2, ceiling - target)
        guard added > 0 else { return }
        step = (added, speed)
        target += added
    }

    private mutating func restartWindow(_ now: Duration) {
        windowStart = now
        windowBytes = 0
        samples = 0
        limitedSamples = 0
    }
}

/// What one host accepts (spec/01 section 6.3).
struct HostLimit: Sendable {
    static let memory: Duration = .seconds(300)

    private var ceiling: Int?
    private var ceilingUntil: Duration = .zero
    private var isPermanent = false
    private var refusals: [Duration] = []
    private(set) var lastRefusal: Duration?
    private(set) var everRefused = false
    /// Refusals since the host last delivered data.
    private var streak = 0
    /// No request before this.
    private(set) var notBefore: Duration = .zero
    /// When the engine itself last cut a response short. The server may count that connection for a
    /// moment longer.
    var lastLocalCancel: Duration?
    /// A TLS or TCP connection has worked in this run.
    var hasSucceeded = false

    func ceiling(at now: Duration) -> Int? { isPermanent || now < ceilingUntil ? ceiling : nil }

    /// `requestedAt`: when the refused request was sent. Requests that were already under way at the
    /// last refusal belong to it. Returns the new ceiling when this is a refusal of its own.
    mutating func refuse(open: Int, requestedAt: Duration, retryAfter: Duration?, backOff: (Int) -> Duration, now: Duration) -> Int? {
        if let retryAfter { notBefore = max(notBefore, now + min(retryAfter, RetryAfter.cap)) }
        if let lastRefusal, requestedAt <= lastRefusal { return nil }
        lastRefusal = now
        everRefused = true
        streak += 1
        notBefore = max(notBefore, now + backOff(streak))
        refusals = refusals.filter { now - $0 < Self.memory } + [now]
        let limit = max(1, open - 2)
        ceiling = min(limit, ceiling(at: now) ?? limit)
        ceilingUntil = now + Self.memory
        if refusals.count >= 3 { isPermanent = true }
        return ceiling
    }

    mutating func delivered() {
        streak = 0
        hasSucceeded = true
    }
}

/// 1, 2, 4, 8, 16, 30, 30... seconds (spec/01 section 8.2).
enum BackOff {
    static func delay(attempt: Int, jitter: Double) -> Duration {
        .seconds(min(30, Double(1 << min(max(attempt - 1, 0), 5))) * jitter)
    }
}

/// Exponentially weighted average, corrected for its start so that the first seconds read right.
struct SpeedMeter: Sendable {
    static let timeConstant = 3.0
    private var weighted = 0.0
    private var weight = 0.0

    mutating func add(bytes: Int64, over interval: Duration) {
        let seconds = interval.seconds
        guard seconds > 0 else { return }
        let keep = exp(-seconds / Self.timeConstant)
        weighted = weighted * keep + Double(bytes) / seconds * (1 - keep)
        weight = weight * keep + (1 - keep)
    }

    var bytesPerSecond: Double { weight > 0 ? weighted / weight : 0 }
}
