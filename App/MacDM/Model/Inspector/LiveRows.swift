import Observation

/// One row of an inspector table. A change of its value redraws that row's cells and nothing else.
@Observable @MainActor
final class LiveRow<Value: Equatable & Sendable>: Identifiable {
    nonisolated let id: String
    fileprivate(set) var value: Value

    init(id: String, value: Value) {
        self.id = id
        self.value = value
    }
}

/// What one update did to a table.
struct RowChanges: Equatable, Sendable {
    var inserted = 0
    var removed = 0
    var updated = 0
    var reordered = false

    var operations: Int { inserted + removed + updated + (reordered ? 1 : 0) }
}

/// The rows of a table that is fed complete lists, once a second. A row keeps its identity, so the
/// selection and the scroll position stay; only what differs is written.
@Observable @MainActor
final class LiveRows<Value: Equatable & Sendable> {
    private(set) var rows: [LiveRow<Value>] = []
    @ObservationIgnored private var byID: [String: LiveRow<Value>] = [:]
    /// The order the items last came in, which is the order without sorting.
    @ObservationIgnored private var sourceOrder: [String] = []
    @ObservationIgnored var areInOrder: ((Value, Value) -> Bool)?

    /// `items` with the same id are told apart by their position among each other.
    @discardableResult
    func apply(_ items: [(id: String, value: Value)]) -> RowChanges {
        var changes = RowChanges()
        var seen: [String: Int] = [:]
        var next: [String: LiveRow<Value>] = Dictionary(minimumCapacity: items.count)
        var order: [String] = []
        order.reserveCapacity(items.count)
        for item in items {
            let count = seen[item.id, default: 0]
            seen[item.id] = count + 1
            let id = count == 0 ? item.id : "\(item.id)#\(count)"
            order.append(id)
            if let row = byID[id] {
                if row.value != item.value {
                    row.value = item.value
                    changes.updated += 1
                }
                next[id] = row
            } else {
                next[id] = LiveRow(id: id, value: item.value)
                changes.inserted += 1
            }
        }
        changes.removed = byID.count - (next.count - changes.inserted)
        byID = next
        sourceOrder = order
        changes.reordered = arrange()
        return changes
    }

    /// Sorts again, after `areInOrder` changed.
    @discardableResult
    func arrange() -> Bool {
        var sorted = sourceOrder.compactMap { byID[$0] }
        if let areInOrder {
            sorted.sort { a, b in
                if areInOrder(a.value, b.value) { return true }
                if areInOrder(b.value, a.value) { return false }
                return a.id.localizedStandardCompare(b.id) == .orderedAscending
            }
        }
        guard !sorted.elementsEqual(rows, by: ===) else { return false }
        rows = sorted
        return true
    }

    func clear() {
        byID = [:]
        sourceOrder = []
        if !rows.isEmpty { rows = [] }
    }

    var ids: Set<String> { Set(byID.keys) }
    subscript(id: String) -> Value? { byID[id]?.value }
}
