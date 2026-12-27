import Foundation

/// Time as the menu bar, Dock, clipboard, and notification code see it, so that tests can drive it.
@MainActor
struct DesktopClock {
    var now: () -> Date = { Date.now }
    var sleep: (Duration) async -> Void = { try? await Task.sleep(for: $0, tolerance: $0 / 5) }
}

/// Passes values on at most once per interval: the first at once, then the latest one when the
/// interval has run out.
@MainActor
final class Throttle<Value: Equatable> {
    private let interval: Duration
    private let clock: DesktopClock
    private let apply: (Value) -> Void
    private var last: Date?
    private var applied: Value?
    private var latest: Value?
    private var waiting = false

    init(interval: Duration = .seconds(1), clock: DesktopClock, apply: @escaping (Value) -> Void) {
        self.interval = interval
        self.clock = clock
        self.apply = apply
    }

    func submit(_ value: Value) {
        latest = value
        guard !waiting else { return }
        let left = last.map { interval - .seconds(clock.now().timeIntervalSince($0)) } ?? .zero
        if left <= .zero {
            deliver()
        } else {
            waiting = true
            Task { [weak self, clock] in
                await clock.sleep(left)
                self?.waiting = false
                self?.deliver()
            }
        }
    }

    private func deliver() {
        guard let latest, latest != applied else { return }
        applied = latest
        last = clock.now()
        apply(latest)
    }
}
