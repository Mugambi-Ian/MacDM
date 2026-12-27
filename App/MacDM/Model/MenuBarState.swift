import AppKit
import MacDMModels

/// What the menu bar item shows (spec/06 section 1.1).
struct MenuBarState: Equatable {
    enum Kind: Equatable {
        case idle, downloading, waiting, failed

        var symbol: String {
            switch self {
            case .idle: "arrow.down.circle"
            case .downloading: "arrow.down.circle.fill"
            case .waiting: "clock.arrow.circlepath"
            case .failed: "exclamationmark.circle"
            }
        }

        var accessibilityText: String {
            switch self {
            case .idle: String(localized: "MacDM, idle")
            case .downloading: String(localized: "MacDM, downloading")
            case .waiting: String(localized: "MacDM, waiting")
            case .failed: String(localized: "MacDM, a download failed")
            }
        }
    }

    var kind = Kind.idle
    var speed: String?

    /// A failure wins, so that it is not hidden by the downloads that carry on.
    static func make(summary: QueueSummary, showSpeed: Bool, failed: Bool) -> MenuBarState {
        if failed { return MenuBarState(kind: .failed) }
        if summary.running > 0 {
            return MenuBarState(kind: .downloading,
                                speed: showSpeed ? Format.speed(summary.totalBytesPerSecond) : nil)
        }
        return MenuBarState(kind: summary.waiting > 0 ? .waiting : .idle)
    }
}

/// Draws the label as one template image. A status item ignores SwiftUI frames, so this is what
/// keeps the width still while the number changes.
@MainActor
enum MenuBarImage {
    private static let font = NSFont.monospacedDigitSystemFont(ofSize: NSFont.systemFontSize, weight: .regular)
    private static let height: CGFloat = 18
    private static let gap: CGFloat = 4

    /// The room kept for the number: the widest of the strings the formatter can be expected to make.
    static let speedWidth: CGFloat = [0, 999, 999_000, 999_900_000, 999_000_000_000]
        .map { width(Format.speed($0)) }
        .max() ?? 0

    private static func width(_ text: String) -> CGFloat {
        (text as NSString).size(withAttributes: [.font: font]).width.rounded(.up)
    }

    static func make(_ state: MenuBarState) -> NSImage {
        let symbol = NSImage(systemSymbolName: state.kind.symbol, accessibilityDescription: nil)?
            .withSymbolConfiguration(.init(pointSize: 15, weight: .regular)) ?? NSImage()
        // One width for every symbol, so that the states don't shift the neighbours either.
        let iconWidth: CGFloat = 19
        let textWidth = state.speed.map { max(speedWidth, width($0)) }
        let size = NSSize(width: iconWidth + (textWidth.map { $0 + gap } ?? 0), height: height)
        let speed = state.speed
        let image = NSImage(size: size, flipped: false) { _ in
            let glyph = symbol.size
            symbol.draw(in: NSRect(x: (iconWidth - glyph.width) / 2, y: (height - glyph.height) / 2,
                                   width: glyph.width, height: glyph.height))
            if let speed {
                let attributes: [NSAttributedString.Key: Any] = [.font: font, .foregroundColor: NSColor.black]
                let text = speed as NSString
                let measured = text.size(withAttributes: attributes)
                text.draw(at: NSPoint(x: size.width - measured.width, y: (height - measured.height) / 2),
                          withAttributes: attributes)
            }
            return true
        }
        image.isTemplate = true
        image.accessibilityDescription = [state.kind.accessibilityText, state.speed].compactMap(\.self)
            .joined(separator: ", ")
        return image
    }
}

/// The lists in the menu bar panel (spec/06 section 1.2).
struct MenuBarLists: Equatable {
    static let activeLimit = 5
    static let recentLimit = 3

    var active: [Job.ID]
    var moreActive: Int
    var recent: [Job.ID]

    /// `jobs` in queue order.
    static func make(_ jobs: [Job], now: Date) -> MenuBarLists {
        let running = jobs.filter { $0.status == .running }
        let day = now.addingTimeInterval(-24 * 60 * 60)
        let recent = jobs
            .filter { $0.status == .completed && ($0.completedAt ?? .distantPast) > day }
            .sorted { ($0.completedAt ?? .distantPast) > ($1.completedAt ?? .distantPast) }
        return MenuBarLists(active: running.prefix(activeLimit).map(\.id),
                            moreActive: max(0, running.count - activeLimit),
                            recent: recent.prefix(recentLimit).map(\.id))
    }
}
