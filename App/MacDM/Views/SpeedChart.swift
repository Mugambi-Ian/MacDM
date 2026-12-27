import Charts
import MacDMModels
import SwiftUI

/// The last minute, one sample a second.
struct SpeedChart: View {
    let samples: [Double]

    var body: some View {
        Chart(Array(samples.enumerated()), id: \.offset) { index, speed in
            LineMark(x: .value("Seconds ago", index - samples.count + 1),
                     y: .value("MB/s", speed / 1_000_000))
        }
        .chartXScale(domain: -59...0)
        .chartXAxis(.hidden)
        .chartYAxisLabel("MB/s")
        .frame(height: 80)
        .accessibilityLabel("Speed over the last minute")
    }
}
