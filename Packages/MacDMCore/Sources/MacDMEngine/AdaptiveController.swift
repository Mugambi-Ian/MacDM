import Foundation
import MacDMModels

/// Decides how many connections a job should have (spec/01 section 6). A pure value; times are
/// passed in. What a particular host refuses is in `HostLimit`.
///
/// It climbs in steps and keeps a step only for what it brings. A step that brings nearly as much as
/// its connections promise doubles the next one, so a server that pays for every connection is
/// followed quickly; a step that brings too little is halved until the count is found beyond which
/// more connections stop paying.
struct AdaptiveController: Sendable {
    static let window: Duration = .seconds(3)
    /// New connections get this long to come up to speed before a window counts.
    static let warmUp: Duration = .seconds(1)
    static let hold: Duration = .seconds(60)
    static let longestHold: Duration = .seconds(300)
    /// A step is kept for this much more speed at least,
    static let requiredGain = 0.03
    /// and for this part of what its connections would bring if each were as fast as those before.
    static let requiredShare = 0.25
    /// With this part of it, the next step is twice as large.
    static let proof = 0.6
    /// A remembered count above this is tried at half before it is trusted.
    static let trustedStart = 16
    /// Within this of the best speed, fewer connections count as just as good.
    static let asGood = 0.98

    private enum Phase: Sendable, Equatable {
        case climbing
        case holding(until: Duration)
    }

    /// A change of the count whose effect is being measured: `before` is the speed at `from`.
    private struct Trial: Sendable {
        var from: Int
        var before: Double
    }

    private(set) var policy: ConnectionPolicy
    private(set) var target: Int
    private var phase = Phase.climbing
    private var holds = 0
    /// More connections, to be kept if they pay.
    private var step: Trial?
    /// Half of a remembered count, to be kept if the other half did not pay.
    private var cut: Trial?
    /// Whether the remembered count is still to be tried at half.
    private var isUnproven: Bool
    /// Whether the count is being tried a step lower, to give back what no longer pays.
    private var isTrimming = false
    /// The smallest count found not to pay.
    private var roof: Int?
    /// The size of the next step.
    private var stride = 0
    /// The speed of each number of connections, as last measured.
    private var measured: [Int: Double] = [:]

    /// The window counts for a decision: the connections asked for have been there throughout.
    private var isMeasuring = false
    private var isGrowing = true
    private var windowStart: Duration
    private var windowOpen = 0
    private var windowBytes: Int64 = 0
    private var samples = 0
    private var limitedSamples = 0

    /// `isRemembered`: `start` is what an earlier download found, at a time that may have been different.
    init(policy: ConnectionPolicy, start: Int, isRemembered: Bool = false, now: Duration) {
        self.policy = policy
        windowStart = now
        switch policy {
        case .adaptive: target = min(max(start, 1), policy.maximum)
        case .fixed: target = policy.maximum
        }
        isUnproven = isRemembered && target > Self.trustedStart
        // The first step is half as many again: a download is short, and small steps cost it time.
        stride = target / 2
    }

    private var isAdaptive: Bool { if case .adaptive = policy { true } else { false } }

    /// The fewest connections that were as fast as any number of them.
    var best: (connections: Int, bytesPerSecond: Double)? {
        guard let top = measured.values.max(), top > 0,
              let count = measured.filter({ $0.value >= top * Self.asGood }).keys.min(), let speed = measured[count] else { return nil }
        return (count, speed)
    }

    /// The smallest step whose effect can be told from the noise of a window.
    static func smallestStep(above count: Int) -> Int { count < 8 ? 4 : max(2, count / 8) }

    /// Whether the connections between `from` and `to` pay for themselves.
    static func pays(from: Int, to: Int, before: Double, after: Double) -> (isKept: Bool, isProven: Bool) {
        guard before > 0, from > 0 else { return (after > 0, false) }
        let promised = Double(to - from) / Double(from)
        let gain = after / before - 1
        return (gain >= max(requiredGain, requiredShare * promised), gain >= proof * promised)
    }

    mutating func setPolicy(_ new: ConnectionPolicy, now: Duration) {
        guard new != policy else { return }
        policy = new
        let wanted = if case .fixed = new { new.maximum } else { min(target, new.maximum) }
        forget()
        move(to: wanted, now)
    }

    /// A host refused connections; carry on from what works.
    mutating func refused(allowed: Int, now: Duration) {
        guard isAdaptive else { return }
        limit(to: allowed, now: now)
    }

    /// No more than `count`, whatever was being tried.
    mutating func limit(to count: Int, now: Duration) {
        guard isAdaptive, target > max(1, count) else { return }
        forget()
        move(to: max(1, count), now)
    }

    /// Call every 250 ms. `open` is the number of connections; `ceiling` is what the hosts and the
    /// other downloads allow.
    mutating func sample(bytes: Int64, limited: Bool, open: Int, ceiling: Int, now: Duration) {
        if !isMeasuring {
            // Still on the way to the count that is to be measured.
            guard isAdaptive, isGrowing ? open >= target : open <= target else { return follow(bytes, limited, open, now) }
            isMeasuring = true
            restartWindow(now + Self.warmUp, open)
            return
        }
        guard now > windowStart else { return }
        windowBytes += bytes
        samples += 1
        if limited { limitedSamples += 1 }
        let elapsed = now - windowStart
        let speed = Double(windowBytes) / elapsed.seconds
        // A step that has plainly brought what it promised is not watched to the end of the window:
        // new connections are still gathering speed, so half a window can only understate it.
        let isPlain = elapsed >= Self.window / 2 && limitedSamples == 0 && roof == nil
            && step.map { Self.pays(from: $0.from, to: target, before: $0.before, after: speed).isProven } == true
        guard elapsed >= Self.window || isPlain else { return }
        let wasLimited = limitedSamples * 5 > samples
        restartWindow(now, open)
        // A capped window says nothing about the server.
        guard !wasLimited else { return }
        if open > 0 { measured[open] = speed }
        guard isAdaptive else { return }
        decide(speed: speed, ceiling: min(ceiling, policy.maximum), now: now)
    }

    /// Windows that decide nothing still tell what a number of connections is worth, as long as the
    /// number stayed the same.
    private mutating func follow(_ bytes: Int64, _ limited: Bool, _ open: Int, _ now: Duration) {
        guard now > windowStart else { return }
        windowBytes += bytes
        samples += 1
        if limited { limitedSamples += 1 }
        guard now - windowStart >= Self.window else { return }
        let speed = Double(windowBytes) / (now - windowStart).seconds
        let isClean = open > 0 && open == windowOpen && limitedSamples * 5 <= samples
        restartWindow(now, open)
        if isClean { measured[open] = speed }
    }

    private mutating func decide(speed: Double, ceiling: Int, now: Duration) {
        if case .holding(let until) = phase {
            guard now >= until else { return }
            phase = .climbing
            roof = nil
            stride = 0
            // In turn: a step up, to find what has become worth having, and a step down, to give back
            // what has stopped paying. Without the second, the first would only ever add.
            isTrimming = holds.isMultiple(of: 2) && target > Self.trustedStart
        } else if let trial = cut {
            cut = nil
            if Self.pays(from: target, to: trial.from, before: speed, after: trial.before).isKept {
                // Those that went were earning their keep.
                let wasTrimming = isTrimming
                isUnproven = false
                isTrimming = false
                move(to: trial.from, now)
                if wasTrimming { rest(now) }
                return
            }
            roof = min(roof ?? trial.from, trial.from)
        } else if let trial = step {
            step = nil
            let verdict = Self.pays(from: trial.from, to: target, before: trial.before, after: speed)
            let smallest = Self.smallestStep(above: trial.from)
            // A large step that brought something, but well short of what it promised, has gone past
            // the point where connections stop paying: that point is looked for inside the step.
            let isInDoubt = verdict.isKept && !verdict.isProven && target - trial.from >= 2 * smallest
            if verdict.isKept, !isInDoubt {
                stride = roof == nil && verdict.isProven ? (target - trial.from) * 2 : 0
            } else {
                roof = target
                let middle = trial.from + (target - trial.from) / 2
                guard middle - trial.from >= smallest else {
                    move(to: trial.from, now)
                    return rest(now)
                }
                step = trial
                return move(to: middle, now)
            }
        }

        if isUnproven {
            guard target > Self.trustedStart else { return isUnproven = false }
            cut = Trial(from: target, before: speed)
            return move(to: target / 2, now)
        }
        if isTrimming {
            guard target > Self.trustedStart else {
                isTrimming = false
                return rest(now)
            }
            cut = Trial(from: target, before: speed)
            return move(to: target - Self.smallestStep(above: target), now)
        }
        let smallest = Self.smallestStep(above: target)
        var next = target + max(stride, smallest)
        if let roof {
            next = target + (roof - target) / 2
            // Between here and what did not pay there is no room for a step that could be judged.
            guard next - target >= smallest else { return rest(now) }
        }
        next = min(next, ceiling)
        // At the ceiling: nothing to try, but it may rise.
        guard next - target >= max(1, smallest / 2) else { return }
        step = Trial(from: target, before: speed)
        move(to: next, now)
    }

    /// Stays where it is for a while, then tries again: the server or the line may have changed.
    private mutating func rest(_ now: Duration) {
        let wait = min(Self.hold * (1 << min(holds, 8)), Self.longestHold)
        holds += 1
        phase = .holding(until: now + wait)
    }

    private mutating func forget() {
        step = nil
        cut = nil
        roof = nil
        stride = 0
        isUnproven = false
        isTrimming = false
        if case .holding = phase { phase = .climbing }
    }

    private mutating func move(to count: Int, _ now: Duration) {
        isGrowing = count >= target
        target = count
        isMeasuring = false
        restartWindow(now, 0)
    }

    private mutating func restartWindow(_ start: Duration, _ open: Int) {
        windowStart = start
        windowOpen = open
        windowBytes = 0
        samples = 0
        limitedSamples = 0
    }
}

/// What one host accepts (spec/01 section 6.3).
struct HostLimit: Sendable {
    static let memory: Duration = .seconds(300)

    /// How long after a refusal the requests that were under way are still counted.
    static let counting: Duration = .seconds(10)

    private var ceiling: Int?
    private var ceilingUntil: Duration = .zero
    private var countingUntil: Duration = .zero
    private var countingCap = Int.max
    private var isPermanent = false
    private var refusals: [Duration] = []
    private(set) var lastRefusal: Duration?
    private(set) var everRefused = false
    /// Refusals since the host last delivered data.
    private var streak = 0
    /// No request before this.
    private(set) var notBefore: Duration = .zero
    /// How long a server may go on counting a connection that the engine closed.
    static let lingering: Duration = .seconds(2)
    /// When the engine itself cut responses short. The server may count each of those connections
    /// for a moment longer, and refuse one request because of it.
    private var localCancels: [Duration] = []

    mutating func cutShort(_ now: Duration) {
        localCancels = localCancels.filter { now - $0 < Self.lingering }.suffix(63) + [now]
    }

    /// Whether a refusal may be put down to a connection the engine closed: once for each of them.
    mutating func excuse(_ now: Duration) -> Bool {
        localCancels.removeAll { now - $0 >= Self.lingering }
        guard !localCancels.isEmpty else { return false }
        localCancels.removeFirst()
        return true
    }
    /// A TLS or TCP connection has worked in this run.
    var hasSucceeded = false

    func ceiling(at now: Duration) -> Int? { isPermanent || now < ceilingUntil ? ceiling : nil }

    /// What an earlier download learned: this host refused beyond `count`.
    init(remembered count: Int? = nil) {
        guard let count else { return }
        ceiling = max(1, count)
        isPermanent = true
    }

    /// `working`: the other connections to this host that have been answered. `requestedAt`: when the
    /// refused request was sent. Requests that were already under way at the last refusal belong to
    /// it. Returns the new ceiling when this is a refusal of its own.
    mutating func refuse(working: Int, requestedAt: Duration, retryAfter: Duration?, backOff: (Int) -> Duration, now: Duration) -> Int? {
        if let retryAfter { notBefore = max(notBefore, now + min(retryAfter, RetryAfter.cap)) }
        if let lastRefusal, requestedAt <= lastRefusal { return nil }
        lastRefusal = now
        everRefused = true
        streak += 1
        notBefore = max(notBefore, now + backOff(streak))
        refusals = refusals.filter { now - $0 < Self.memory } + [now]
        let limit = max(1, working)
        let known = ceiling(at: now)
        ceiling = min(limit, known ?? limit)
        // Requests sent before this refusal may still be answered: each one that is counts.
        countingUntil = now + Self.counting
        countingCap = known ?? .max
        ceilingUntil = now + Self.memory
        if refusals.count >= 3 { isPermanent = true }
        return ceiling
    }

    /// `working`: the connections to this host that have been answered, this one included.
    mutating func delivered(working: Int, now: Duration) {
        streak = 0
        hasSucceeded = true
        if now < countingUntil, let known = ceiling, working > known { ceiling = min(working, countingCap) }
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
