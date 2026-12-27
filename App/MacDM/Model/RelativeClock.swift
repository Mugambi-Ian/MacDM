import Foundation
import Observation
import SwiftUI

/// The moment that every relative date in the app is measured from, so that they all change together.
@Observable @MainActor
final class RelativeClock {
    static let shared = RelativeClock()
    static let interval = Duration.seconds(10)

    private(set) var now: Date
    @ObservationIgnored private var viewers = 0
    @ObservationIgnored private var ticking: Task<Void, Never>?

    init(now: Date = .now) { self.now = now }

    func tick(_ date: Date = .now) { now = date }

    /// Ticks while a window that shows dates is open; one timer however many there are.
    func run() async {
        viewers += 1
        if viewers == 1 {
            tick()
            ticking = Task { [weak self] in
                while !Task.isCancelled {
                    try? await Task.sleep(for: Self.interval)
                    if !Task.isCancelled { self?.tick() }
                }
            }
        }
        while !Task.isCancelled { try? await Task.sleep(for: .seconds(86_400)) }
        viewers -= 1
        if viewers == 0 { ticking?.cancel() }
    }
}
