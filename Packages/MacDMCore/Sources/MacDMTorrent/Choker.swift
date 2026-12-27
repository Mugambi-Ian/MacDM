import Foundation

/// Chooses whom to upload to (spec/13 section 6.8).
struct Choker {
    static let interval = Duration.seconds(10)
    static let optimisticInterval = Duration.seconds(30)

    struct Candidate {
        var id: SourceID
        /// Bytes per second: from the peer while downloading, to the peer while seeding.
        var rate: Double
        /// Asked us for data at least once a while ago and got none: must not hold a regular slot.
        var isSnubbed: Bool
    }

    private(set) var optimistic: SourceID?
    private var optimisticSince: Duration?

    /// The peers to unchoke, among those that are interested. One of the slots is the optimistic
    /// one, when there are at least two.
    mutating func choose(_ interested: [Candidate], slots: Int, now: Duration) -> Set<SourceID> {
        let slots = max(1, slots)
        guard interested.count > slots else {
            optimistic = nil
            optimisticSince = nil
            return Set(interested.map(\.id))
        }
        let regular = slots > 1 ? slots - 1 : 1
        let ranked = interested.filter { !$0.isSnubbed }.shuffled().sorted { $0.rate > $1.rate }
        var chosen = Set(ranked.prefix(regular).map(\.id))
        guard slots > 1 else { return chosen.isEmpty ? Set(interested.prefix(1).map(\.id)) : chosen }

        let rest = interested.map(\.id).filter { !chosen.contains($0) }
        let isDue = optimisticSince.map { now - $0 >= Self.optimisticInterval } ?? true
        if isDue || optimistic.map({ !rest.contains($0) }) ?? true {
            optimistic = rest.filter { $0 != optimistic }.randomElement() ?? rest.first
            optimisticSince = now
        }
        if let optimistic { chosen.insert(optimistic) }
        // Snubbed peers may leave slots free.
        for id in rest where chosen.count < slots { chosen.insert(id) }
        return chosen
    }
}
