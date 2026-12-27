import MacDMModels
import SwiftUI

/// The whole file, with the ranges received so far.
struct SegmentMap: View {
    let segments: [SegmentSnapshot]
    let total: Int64
    let sources: [SourceStatus]
    @Environment(\.colorSchemeContrast) private var contrast
    @State private var tooltip = ""

    static let size = CGSize(width: 356, height: 28)

    var body: some View {
        Canvas { context, size in
            let frame = CGRect(origin: .zero, size: size)
            context.clip(to: Path(roundedRect: frame, cornerRadius: 5))
            context.fill(Path(frame), with: .style(.quaternary))
            guard total > 0 else { return }
            let scale = size.width / Double(total)
            func rect(_ from: Int64, _ to: Int64) -> CGRect {
                CGRect(x: Double(from) * scale, y: 0, width: max(0, Double(to - from) * scale), height: size.height)
            }
            for segment in segments {
                // Each mirror gets its own strength of the accent colour.
                let opacity = max(0.45, 1 - Double(segment.sourceIndex) * 0.2)
                context.fill(Path(rect(segment.start, segment.cursor)), with: .color(.accentColor.opacity(opacity)))
                if segment.state == .active && segment.cursor < segment.end {
                    var head = rect(segment.cursor, segment.cursor)
                    head.size.width = 2
                    context.fill(Path(head), with: .color(.accentColor))
                    context.fill(Path(head), with: .color(.white.opacity(0.4)))
                }
                if contrast == .increased {
                    context.stroke(Path(rect(segment.start, segment.end)), with: .foreground, lineWidth: 1)
                }
            }
        }
        .frame(width: Self.size.width, height: Self.size.height)
        .overlay {
            if contrast == .increased { RoundedRectangle(cornerRadius: 5).stroke(.primary) }
        }
        .onContinuousHover { phase in
            if case .active(let point) = phase { tooltip = describe(point.x) }
        }
        .help(tooltip)
        .accessibilityElement()
        .accessibilityLabel("Segment map")
        .accessibilityValue(accessibilityValue)
    }

    private var accessibilityValue: String {
        let received = segments.reduce(0) { $0 + $1.cursor - $1.start }
        let percent = Format.percent(total > 0 ? Double(received) / Double(total) : 0)
        return String(localized: "\(percent) complete in \(segments.count) segments")
    }

    private func describe(_ x: Double) -> String {
        guard total > 0 else { return "" }
        let offset = Int64(Double(total) * min(max(x / Self.size.width, 0), 1))
        guard let segment = segments.first(where: { offset >= $0.start && offset < $0.end }) else { return "" }
        let host = sources.first { $0.index == segment.sourceIndex }?.host ?? ""
        return String(localized: "\(Format.bytes(segment.start)) – \(Format.bytes(segment.end)) from \(host)")
    }
}
