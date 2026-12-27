import Charts
import SwiftUI

struct InspectorSpeedTab: View {
    let inspector: InspectorModel

    var body: some View {
        if let points = inspector.speeds?.points, points.count > 1, let last = points.last {
            VStack(alignment: .leading, spacing: 8) {
                HStack(spacing: 16) {
                    Label("Download \(Format.speed(last.down))", systemImage: "arrow.down")
                    Label("Upload \(Format.speed(last.up))", systemImage: "arrow.up")
                }
                .monospacedDigit()
                chart(points, end: last.time)
                Text("The last 30 minutes, since MacDM was opened.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            .padding(12)
            .accessibilityIdentifier("inspector.speed")
        } else {
            ContentUnavailableView("No Speeds Yet", systemImage: "chart.xyaxis.line",
                                   description: Text("They are recorded while the torrent downloads or seeds"))
        }
    }

    private func chart(_ points: [SpeedLog.Point], end: ContinuousClock.Instant) -> some View {
        let download = String(localized: "Download"), upload = String(localized: "Upload")
        return Chart {
            ForEach(points, id: \.time) { point in
                let minutes = (point.time - end) / .seconds(60)
                LineMark(x: .value("Minutes", minutes), y: .value("MB/s", point.down / 1_000_000),
                         series: .value("Direction", download))
                    .foregroundStyle(by: .value("Direction", download))
                    .lineStyle(StrokeStyle(lineWidth: 1.5))
                LineMark(x: .value("Minutes", minutes), y: .value("MB/s", point.up / 1_000_000),
                         series: .value("Direction", upload))
                    .foregroundStyle(by: .value("Direction", upload))
                    // Told apart without colour too.
                    .lineStyle(StrokeStyle(lineWidth: 1.5, dash: [4, 3]))
            }
        }
        .chartForegroundStyleScale([download: Color.blue, upload: Color.green])
        .chartXScale(domain: -30...0)
        .chartXAxisLabel("Minutes")
        .chartYAxisLabel("MB/s")
        .frame(maxHeight: .infinity)
        .accessibilityLabel("Speed over the last 30 minutes")
    }
}
