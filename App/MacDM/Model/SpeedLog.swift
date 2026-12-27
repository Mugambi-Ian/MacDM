import Foundation

/// Download and upload speed over the last half hour, averaged over steps of five seconds.
struct SpeedLog: Equatable {
    struct Point: Equatable {
        var time: ContinuousClock.Instant
        var down: Double
        var up: Double
        fileprivate var samples = 1.0
    }

    static let span = Duration.seconds(1_800)
    static let step = Duration.seconds(5)

    private(set) var points: [Point] = []

    mutating func add(down: Double, up: Double, at time: ContinuousClock.Instant) {
        let down = Self.usable(down), up = Self.usable(up)
        if var last = points.last, time - last.time < Self.step {
            last.samples += 1
            last.down += (down - last.down) / last.samples
            last.up += (up - last.up) / last.samples
            points[points.count - 1] = last
        } else {
            points.append(Point(time: time, down: down, up: up))
            points.removeAll { time - $0.time > Self.span }
        }
    }

    private static func usable(_ speed: Double) -> Double { speed.isFinite ? min(max(0, speed), 1e15) : 0 }
}
