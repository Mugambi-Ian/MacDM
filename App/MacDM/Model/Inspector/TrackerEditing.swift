import Foundation
import MacDMModels

/// Changes to a tracker list, in tiers.
enum TrackerList {
    static let maximumText = 300_000

    /// One address per line; an empty line starts a further tier.
    static func tiers(_ text: String) -> [[String]] {
        var tiers: [[String]] = [[]]
        for line in text.prefix(maximumText).split(omittingEmptySubsequences: false, whereSeparator: \.isNewline) {
            let address = line.trimmingCharacters(in: .whitespaces)
            if !address.isEmpty {
                tiers[tiers.count - 1].append(address)
            } else if tiers.last?.isEmpty == false {
                tiers.append([])
            }
        }
        return tiers.filter { !$0.isEmpty }
    }

    struct Place: Equatable {
        var tier: Int
        var position: Int
    }

    /// One step up or down: within the tier, then into the neighbouring one. Down from the end of the
    /// last tier makes a tier of its own. nil when it cannot go further.
    static func moved(_ tiers: [[String]], _ place: Place, up: Bool) -> (tiers: [[String]], place: Place)? {
        guard tiers.indices.contains(place.tier), tiers[place.tier].indices.contains(place.position) else { return nil }
        var tiers = tiers
        var place = place
        let next = place.position + (up ? -1 : 1)
        if tiers[place.tier].indices.contains(next) {
            tiers[place.tier].swapAt(place.position, next)
            place.position = next
            return (tiers, place)
        }
        let isAlone = tiers[place.tier].count == 1
        let target = place.tier + (up ? -1 : 1)
        guard target >= 0, target < tiers.count || !isAlone else { return nil }
        let address = tiers[place.tier].remove(at: place.position)
        if target == tiers.count { tiers.append([]) }
        place = Place(tier: target, position: up ? tiers[target].count : 0)
        tiers[target].insert(address, at: place.position)
        if isAlone {
            tiers.remove(at: up ? target + 1 : target - 1)
            if !up { place.tier -= 1 }
        }
        return (tiers, place)
    }
}

// The owner's tracker list (spec/13 sections 20.7 and 20.18).
extension InspectorModel {
    func trackerIDs(_ ids: Set<String>) -> Set<String> { ids.filter { trackers[$0]?.kind == .tracker } }

    /// Where the rows are in `tiers`. A row whose host is not there any more is left out: the list has
    /// changed since it was drawn.
    private func places(_ ids: Set<String>, in tiers: [[String]]) -> [(id: String, place: TrackerList.Place)] {
        trackers.rows.compactMap { row in
            guard ids.contains(row.id), row.value.kind == .tracker, let tier = row.value.tier, let position = row.value.position,
                  tiers.indices.contains(tier - 1), tiers[tier - 1].indices.contains(position),
                  TrackerValue.host(of: tiers[tier - 1][position]) == row.value.host
                      || URLComponents(string: tiers[tier - 1][position])?.host == nil else { return nil }
            return (row.id, TrackerList.Place(tier: tier - 1, position: position))
        }
    }

    // MARK: Addresses

    func showAddresses(_ ids: Set<String>) async {
        guard let id = shown else { return }
        let tiers = await app.queue.trackerAddresses(id)
        guard shown == id else { return }
        for (row, place) in places(ids, in: tiers) { shownAddresses[row] = tiers[place.tier][place.position] }
    }

    /// nil: all of them.
    func hideAddresses(_ ids: Set<String>? = nil) {
        guard !shownAddresses.isEmpty else { return }
        shownAddresses = ids.map { ids in shownAddresses.filter { !ids.contains($0.key) } } ?? [:]
    }

    func toggleAddresses(_ ids: Set<String>) async {
        if addressesAreShown(ids) { hideAddresses(ids) } else { await showAddresses(ids) }
    }

    func addressesAreShown(_ ids: Set<String>) -> Bool {
        let ids = trackerIDs(ids)
        return !ids.isEmpty && ids.allSatisfy { shownAddresses[$0] != nil }
    }

    /// The client puts the tracker that works first, so a row can come to stand for another address.
    func refreshShownAddresses(_ id: Job.ID) async {
        guard !shownAddresses.isEmpty else { return }
        let tiers = await app.queue.trackerAddresses(id)
        guard shown == id, !Task.isCancelled else { return }
        let new = Dictionary(uniqueKeysWithValues: places(Set(shownAddresses.keys), in: tiers).map { ($0.id, tiers[$0.place.tier][$0.place.position]) })
        if new != shownAddresses { shownAddresses = new }
    }

    func copyAddresses(_ ids: Set<String>) async {
        guard let id = shown else { return }
        let tiers = await app.queue.trackerAddresses(id)
        let addresses = places(ids, in: tiers).map { tiers[$0.place.tier][$0.place.position] }
        if shown == id, !addresses.isEmpty { app.copy(addresses.joined(separator: "\n")) }
    }

    // MARK: Changing the list

    /// Adds the lines of `text` as further tiers. False: nothing was added, and `trackerProblem` says why.
    @discardableResult
    func addTrackers(_ text: String) async -> Bool {
        await change { tiers in
            let new = TrackerList.tiers(text)
            guard !new.isEmpty else { return .failure(.init(text: String(localized: "Enter at least one tracker address."))) }
            guard !Set(new.joined()).isSubset(of: Set(tiers.joined())) else {
                return .failure(.init(text: String(localized: "The torrent has these trackers already.")))
            }
            return .success((tiers + new, nil))
        }
    }

    func removeTrackers(_ ids: Set<String>) async {
        await change { tiers in
            var tiers = tiers
            let places = self.places(ids, in: tiers).map(\.place)
            for place in places.sorted(by: { ($0.tier, $0.position) > ($1.tier, $1.position) }) {
                tiers[place.tier].remove(at: place.position)
            }
            return .success((tiers.filter { !$0.isEmpty }, nil))
        }
    }

    func moveTracker(_ id: String, up: Bool) async {
        await change { tiers in
            guard let place = self.places([id], in: tiers).first?.place,
                  let moved = TrackerList.moved(tiers, place, up: up) else { return .success((tiers, nil)) }
            return .success((moved.tiers, moved.place))
        }
    }

    /// Only for the state of a button, so it goes by what is shown.
    func canMoveTracker(up: Bool) -> Bool {
        guard canEditTrackers, trackerSelection.count == 1, let id = trackerSelection.first, let row = trackers[id],
              row.kind == .tracker, let tier = row.tier, let position = row.position else { return false }
        if up { return tier > 1 || position > 0 }
        let all = trackers.rows.map(\.value).filter { $0.kind == .tracker }
        return position > 0 || all.contains { ($0.tier ?? 0) > tier || $0.tier == tier && ($0.position ?? 0) > position }
    }

    /// In full, for the tracker that is selected, or else the first that has something to say: the
    /// column has no room for it.
    var trackerReason: String? {
        let told = trackers.rows.filter { !$0.value.error.isEmpty }
        guard let row = told.first(where: { trackerSelection.contains($0.id) }) ?? (trackerSelection.isEmpty ? told.first : nil) else { return nil }
        let reason = "\(row.value.host): \(row.value.error)"
        guard row.value.state == .refused, canEditTrackers else { return reason }
        return reason + " " + String(localized: "If you trust it, remove it and add it again yourself.")
    }

    struct TrackerProblem: Error { var text: String }

    /// One change at a time, on the list as it is now, which can be undone. The row that `edit` moved
    /// is selected again.
    @discardableResult
    private func change(_ edit: ([[String]]) -> Result<([[String]], TrackerList.Place?), TrackerProblem>) async -> Bool {
        guard canEditTrackers, let id = shown else { return false }
        isChangingTrackers = true
        defer { isChangingTrackers = false }
        trackerProblem = nil
        let old = await app.queue.trackerAddresses(id)
        guard shown == id else { return false }
        switch edit(old) {
        case .failure(let problem):
            trackerProblem = problem.text
            return false
        case .success((let new, let place)):
            guard new != old else { return true }
            trackerRowToSelect = place.map {
                TrackerValue.rowID(tier: $0.tier, position: $0.position, host: TrackerValue.host(of: new[$0.tier][$0.position]))
            }
            guard await setTrackers(new, of: id) else { return false }
            registerUndo(to: old, from: new, of: id)
            return true
        }
    }

    private func setTrackers(_ new: [[String]], of id: Job.ID) async -> Bool {
        do {
            try await app.queue.setTrackers(id, new)
        } catch {
            trackerRowToSelect = nil
            if shown == id { trackerProblem = error.message }
            return false
        }
        await refresh()
        return true
    }

    private func registerUndo(to old: [[String]], from new: [[String]], of id: Job.ID) {
        guard let undoManager else { return }
        undoManager.beginUndoGrouping()
        undoManager.registerUndo(withTarget: self) { inspector in
            MainActor.assumeIsolated {
                // At once, so that it counts as the redo.
                inspector.registerUndo(to: new, from: old, of: id)
                Task { await inspector.setTrackers(old, of: id) }
            }
        }
        undoManager.setActionName(String(localized: "Tracker Change"))
        undoManager.endUndoGrouping()
    }

    /// Called whenever the rows were written: a list that was changed comes back through the queue.
    func selectMovedTracker() {
        guard let row = trackerRowToSelect, trackers.ids.contains(row) else { return }
        trackerRowToSelect = nil
        trackerSelection = [row]
    }
}
