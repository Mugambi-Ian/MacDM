import AppKit
import MacDMModels

/// What the Dock icon shows (spec/06 section 4).
struct DockState: Equatable {
    var badge: String?
    var fraction: Double?

    static func make(_ summary: QueueSummary) -> DockState {
        guard summary.running > 0 else { return DockState() }
        let fraction = summary.aggregateFraction.flatMap { $0.isFinite ? min(1, max(0, $0)) : nil }
        return DockState(badge: String(summary.running), fraction: fraction)
    }
}

@MainActor
protocol DockTileShowing: AnyObject {
    func show(_ state: DockState)
}

final class SystemDockTile: DockTileShowing {
    private var view: DockProgressView?

    func show(_ state: DockState) {
        let tile = NSApplication.shared.dockTile
        tile.badgeLabel = state.badge
        if let fraction = state.fraction {
            let view = view ?? DockProgressView()
            self.view = view
            view.fraction = fraction
            if tile.contentView !== view { tile.contentView = view }
        } else {
            tile.contentView = nil
            view = nil
        }
        tile.display()
    }
}

/// The app icon with a thin bar across the bottom.
private final class DockProgressView: NSView {
    var fraction = 0.0

    override func draw(_ dirtyRect: NSRect) {
        NSApplication.shared.applicationIconImage.draw(in: bounds)
        let height = bounds.height * 0.09
        let track = NSRect(x: bounds.width * 0.08, y: bounds.height * 0.06, width: bounds.width * 0.84, height: height)
        NSColor.black.withAlphaComponent(0.6).setFill()
        NSBezierPath(roundedRect: track, xRadius: height / 2, yRadius: height / 2).fill()
        var filled = track.insetBy(dx: 1.5, dy: 1.5)
        filled.size.width = max(filled.height, filled.width * fraction)
        NSColor.white.setFill()
        NSBezierPath(roundedRect: filled, xRadius: filled.height / 2, yRadius: filled.height / 2).fill()
    }
}

/// The Dock icon's own menu.
enum DockMenu {
    enum Command: Equatable { case newDownload, addFromClipboard, pauseAll, resumeAll }
    enum Item: Equatable {
        case command(Command, title: String)
        case separator
        /// An active download's name; not clickable.
        case info(String)
    }

    static let nameLimit = 5

    static func items(activeNames: [String]) -> [Item] {
        var items: [Item] = [
            .command(.newDownload, title: String(localized: "New Download…")),
            .command(.addFromClipboard, title: String(localized: "Add from Clipboard")),
            .separator,
            .command(.pauseAll, title: String(localized: "Pause All")),
            .command(.resumeAll, title: String(localized: "Resume All")),
        ]
        if !activeNames.isEmpty {
            items.append(.separator)
            items += activeNames.prefix(nameLimit).map { .info($0) }
        }
        return items
    }

    @MainActor
    static func menu(_ items: [Item], perform: @escaping (Command) -> Void) -> NSMenu {
        let menu = NSMenu()
        menu.autoenablesItems = false
        for item in items {
            switch item {
            case .command(let command, let title):
                menu.addItem(ClosureMenuItem(title: title) { perform(command) })
            case .separator:
                menu.addItem(.separator())
            case .info(let name):
                let entry = NSMenuItem(title: name, action: nil, keyEquivalent: "")
                entry.isEnabled = false
                menu.addItem(entry)
            }
        }
        return menu
    }
}

private final class ClosureMenuItem: NSMenuItem {
    private let run: () -> Void

    init(title: String, run: @escaping () -> Void) {
        self.run = run
        super.init(title: title, action: #selector(choose), keyEquivalent: "")
        target = self
    }

    @available(*, unavailable)
    required init(coder: NSCoder) { fatalError("Not used in a nib") }

    @objc private func choose() { run() }
}
