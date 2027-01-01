import Foundation
import MacDMModels

/// Why a job stopped.
enum Ending: Sendable, Equatable {
    case finished
    /// The owner or the queue asked.
    case paused
    /// The engine decided (spec/01 section 8.1, "pausing").
    case pausing(PauseReason)
    case failed(EngineError)
    case cancelled(deletePartFile: Bool)
}

extension Ending? {
    /// The first reason stands: losing the network must not turn "delete" into "pause".
    mutating func settle(_ ending: Ending) { self = self ?? ending }
}

/// One URL of a running job.
struct SourceRuntime: Sendable {
    enum Phase: Sendable, Equatable {
        /// Being probed or compared with the primary.
        case checking
        case ready
        case dead(reason: String)
    }

    let index: Int
    let role: SourceRole
    var original: URL
    var final: URL?
    var validators = Validators()
    var phase = Phase.checking

    /// No requests before this.
    var restingUntil: Duration = .zero
    /// After a rest: one connection until it delivers.
    var isOnProbation = false
    var consecutiveErrors = 0
    var violations = 0
    /// Set while the primary has a fatal error but mirrors carry on: it is tried again now and then.
    var fatalError: EngineError?

    var isResolving = false
    var lastResolve: Duration?
    /// Has delivered data since the last re-resolve.
    var hasDelivered = false

    var bytes: Int64 = 0
    var sampledBytes: Int64 = 0
    var meter = SpeedMeter()

    var url: URL { final ?? original }
    var host: String { url.hostKey }

    func isUsable(_ now: Duration) -> Bool { phase == .ready && !isResolving && now >= restingUntil }

    func state(_ now: Duration) -> SourceState {
        switch phase {
        case .checking: .unknown
        case .ready: now < restingUntil || isOnProbation ? .quarantined : .ok
        case .dead(let reason): .dead(reason: reason)
        }
    }

    var resume: SourceResume {
        var isDead = false
        if case .dead = phase { isDead = true }
        return SourceResume(originalURL: original, finalURL: final, etag: validators.etag, lastModified: validators.lastModified, isDead: isDead)
    }
}

struct ConnectionRecord: Sendable {
    enum Phase: Sendable { case idle, fetching, backingOff }

    let connection: Connection
    var task: Task<Void, Never>?
    var source: Int
    let openedAt: Duration
    var requestedAt: Duration = .zero
    var phase = Phase.idle
    /// Position in the back-off sequence.
    var failures = 0
    var bytesSinceFailure: Int64 = 0
    /// To be closed because there are more connections than wanted.
    var isSurplus = false
    /// The server has accepted a request on it.
    var hasDelivered = false
    /// Refusals in a row that were put down to a connection the engine had just closed.
    var excuses = 0
}

/// Everything about a running job that more than one thread touches. Protected by the job lock.
struct JobState: Sendable {
    var ending: Ending?
    var resumeOnStop: ResumeState?

    // Set once by `prepare`.
    var part: PartFile?
    var map = SegmentMap(segments: [], total: 0)
    var isRanged = false
    var isAdoptedFrom: AdoptionOrigin?
    var contentType: String?
    var fileName = ""
    /// The source the others are compared with: the primary, unless it was dead from the start.
    var reference = 0
    var isRunning = false

    var requests: RequestFactory
    var sources: [SourceRuntime] = []
    var hosts: [String: HostLimit] = [:]
    /// What the other downloads leave of each host (`HostBudget`).
    var shares: [String: Int] = [:]
    var connections: [SegmentMap.ConnectionID: ConnectionRecord] = [:]
    var nextConnection = 0
    var controller: AdaptiveController
    var policy: ConnectionPolicy
    /// Re-resolves and mirror checks in progress.
    var helpers: [Int: Task<Void, Never>] = [:]
    var nextHelper = 0
    var pendingMirrors = 0
    /// Responses without ranges that ended before the file did. Nothing of them is kept, so the bytes
    /// they brought are no progress.
    var brokenStreams = 0

    var meter = SpeedMeter()
    var startedAt: Duration = .zero
    var written: Int64 = 0
    var sampledWritten: Int64 = 0
    var lastSample: Duration = .zero
    var lastCheckpoint: Duration = .zero
    var limiterWaited = false
    var limiterActive = false
    /// The stall rule counts from here.
    var lastActivity: Duration = .zero
    /// Waits that the server asked for since the last byte.
    var grantedWaits = 0
    var offlineSince: Duration?

    /// The newest state known to be on the disk.
    var durable: ResumeState?
    var savedAtWritten: Int64 = -1
    var isCheckpointing = false
    /// `fsync` failed: what was written since `durable` may be lost, so no newer state may be saved.
    var isDurabilityLost = false

    /// How often a server may ask for patience without delivering anything.
    static let maximumGrantedWaits = 5

    /// The server said when to come back: until then, silence is no stall.
    mutating func grantWait(_ retryAfter: Duration?, now: Duration) {
        guard let retryAfter, grantedWaits < Self.maximumGrantedWaits else { return }
        grantedWaits += 1
        lastActivity = max(lastActivity, now + min(retryAfter, RetryAfter.cap))
    }

    var total: Int64? { map.total }
    var aggregateSpeed: Double { meter.bytesPerSecond }

    /// Section 5: what one connection brings in four seconds, between 512 KiB and 4 MiB. Less is not
    /// worth a request of its own; more would leave connections without work near the end.
    var minSplit: Int64 {
        Self.minSplit(bytesPerSecond: aggregateSpeed, connections: connections.values.count { $0.phase == .fetching })
    }

    static let smallestSplit: Int64 = 512 * 1024
    static let largestSplit: Int64 = 4 * 1024 * 1024

    static func minSplit(bytesPerSecond speed: Double, connections: Int) -> Int64 {
        guard speed > 0 else { return largestSplit }
        let each = speed / Double(max(1, connections))
        return min(largestSplit, max(smallestSplit, SegmentMap.alignDown(Int64(min(each * 4, 1e12)))))
    }

    /// How many connections `host` takes: what it has refused, and what the other downloads leave.
    func room(on host: String, _ now: Duration) -> Int {
        min(hosts[host]?.ceiling(at: now) ?? ConnectionPolicy.maximumConnections, shares[host] ?? ConnectionPolicy.maximumConnections)
    }

    private func usableHosts(_ now: Duration) -> Set<String> { Set(sources.filter { $0.isUsable(now) }.map(\.host)) }

    /// The sum of what the usable hosts allow.
    func hostCeiling(_ now: Duration) -> Int {
        min(usableHosts(now).reduce(0) { $0 + room(on: $1, now) }, ConnectionPolicy.maximumConnections)
    }

    /// The sum of what the other downloads leave, whatever the hosts have refused.
    func shareCeiling(_ now: Duration) -> Int {
        min(usableHosts(now).reduce(0) { $0 + (shares[$1] ?? ConnectionPolicy.maximumConnections) }, ConnectionPolicy.maximumConnections)
    }

    /// The connections to have now.
    func wanted(_ now: Duration) -> Int { min(controller.target, max(1, hostCeiling(now))) }

    /// Connections whose first request is still unanswered.
    var unanswered: Int { connections.values.count { !$0.hasDelivered && $0.phase == .fetching } }
    var answered: Int { connections.values.count { $0.hasDelivered } }
    func answered(host: String) -> Int { connections.values.count { $0.hasDelivered && sources[$0.source].host == host } }

    /// How many requests may wait for their first answer at a time: a server that refuses is asked
    /// for a few connections too many, not for all of a large step.
    static func unansweredAllowed(answered: Int) -> Int { max(8, answered / 4) }

    func openConnections(source: Int) -> Int { connections.values.count { $0.source == source } }
    func openConnections(host: String) -> Int { connections.values.count { sources[$0.source].host == host } }

    /// Section 11 step 3. `current` is the source of a connection that already exists.
    func chooseSource(for current: Int?, _ now: Duration) -> Int? {
        func has(roomOn source: SourceRuntime) -> Bool {
            guard source.isUsable(now), now >= (hosts[source.host]?.notBefore ?? .zero) else { return false }
            if source.index == current { return true }
            if source.isOnProbation, openConnections(source: source.index) > 0 { return false }
            return openConnections(host: source.host) < room(on: source.host, now)
        }
        let candidates = sources.filter { has(roomOn: $0) }
        guard !candidates.isEmpty else { return nil }
        let counts = Dictionary(uniqueKeysWithValues: candidates.map { ($0.index, openConnections(source: $0.index)) })
        if let current, let mine = counts[current] {
            // Stay, unless another source would otherwise never be tried.
            guard mine > 1, let unused = counts.filter({ $0.value == 0 }).keys.min() else { return current }
            return unused
        }
        if let unused = candidates.first(where: { counts[$0.index] == 0 }) { return unused.index }
        if candidates.contains(where: { $0.meter.bytesPerSecond == 0 }) {
            return candidates.min { counts[$0.index, default: 0] < counts[$1.index, default: 0] }?.index
        }
        func speed(_ source: SourceRuntime) -> Double { source.meter.bytesPerSecond / Double(max(1, counts[source.index, default: 1])) }
        return candidates.max { speed($0) < speed($1) }?.index
    }

    /// Sources that may still deliver something.
    var hasLivingSource: Bool {
        sources.contains { source in
            if case .dead = source.phase { return false }
            return source.fatalError == nil
        }
    }

    func hasAlternative(to index: Int) -> Bool {
        sources.contains { $0.index != index && $0.phase == .ready && $0.fatalError == nil }
    }

    func resumeState(jobID: Job.ID) -> ResumeState? {
        guard let part else { return resumeOnStop }
        var segments = map.snapshot
        // Without ranges nothing can be continued, so the state never claims that it can.
        if !isRanged, !map.isComplete { segments = segments.map { Segment(start: $0.start, end: $0.end) } }
        let validators = sources.indices.contains(reference) ? sources[reference].validators : Validators()
        return ResumeState(jobID: jobID, partPath: part.path, total: map.total, etag: validators.etag,
                           lastModified: validators.lastModified, segments: segments, sources: sources.map(\.resume),
                           adoptedFrom: isAdoptedFrom)
    }
}
