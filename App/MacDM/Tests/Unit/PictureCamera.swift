import AppKit
import Foundation
import SwiftUI
import Testing
@testable import MacDM

/// Writes pictures of views, for looking at them without a screen. `MACDM_VIEW_PICTURES` names the
/// folder; with `xcodebuild` it is passed on as `TEST_RUNNER_MACDM_VIEW_PICTURES`.
@MainActor
struct PictureCamera {
    nonisolated static let variable = "MACDM_VIEW_PICTURES"
    nonisolated static var folder: URL? {
        ProcessInfo.processInfo.environment[variable].flatMap { $0.isEmpty ? nil : URL(filePath: $0, directoryHint: .isDirectory) }
    }

    enum Height {
        case fixed(Double)
        /// What the view asks for.
        case own
        /// Everything inside its outer scroll view.
        case whole(startingAt: Double)
    }

    /// A window that is never on a screen but draws like the one in front, at two pixels a point.
    private final class Studio: NSWindow {
        override var isKeyWindow: Bool { true }
        override var isMainWindow: Bool { true }
        override var canBecomeKey: Bool { true }
        override var canBecomeMain: Bool { true }
        override var backingScaleFactor: CGFloat { 2 }
        override func constrainFrameRect(_ frameRect: NSRect, to screen: NSScreen?) -> NSRect { frameRect }
    }

    /// The system keeps the arrangement of every toolbar it has seen; those of the pictures are taken out again.
    static let toolbarPrefix = "pictures-"

    private static func close(_ window: NSWindow) {
        window.close()
        for key in UserDefaults.standard.dictionaryRepresentation().keys where key.hasPrefix("NSToolbar Configuration \(toolbarPrefix)") {
            UserDefaults.standard.removeObject(forKey: key)
        }
    }

    static let styles: [(name: String, appearance: NSAppearance.Name)] = [("light", .aqua), ("dark", .darkAqua)]

    /// `make` is called once for each appearance. `then` runs when the view has appeared.
    static func take(_ name: String, width: Double, height: Height = .own, sidebar: AnyView? = nil,
                     then: @MainActor () async -> Void = {}, _ make: @MainActor () -> some View) async throws {
        let asWindow = sidebar != nil
        for style in styles {
            let window = window(style.appearance, titled: asWindow)
            defer { close(window) }
            let host = NSHostingView(rootView: AnyView(make().environment(\.controlActiveState, .key)))
            if asWindow { host.sceneBridgingOptions = [.toolbars, .title] }
            var size = NSSize(width: width, height: 600)
            switch height {
            case .fixed(let fixed): size.height = fixed
            case .whole(let start): size.height = start
            case .own: size.height = max(host.fittingSize.height, 20)
            }
            window.contentView = host
            window.setContentSize(size)
            await settle(host)
            await then()
            await settle(host)
            for _ in 0..<4 {
                var wanted = size.height
                switch height {
                case .fixed: break
                case .own: wanted = max(host.fittingSize.height, 20)
                case .whole:
                    if let scroll = outerScrollView(host), let document = scroll.documentView {
                        wanted = max(size.height + document.frame.height - scroll.contentView.bounds.height
                            + scroll.contentInsets.top + scroll.contentInsets.bottom, 100)
                    }
                }
                guard abs(wanted - size.height) > 0.5 else { break }
                size.height = min(wanted.rounded(.up), 6_000)
                window.setContentSize(size)
                await settle(host)
            }
            let shown = asWindow ? (host.superview ?? host) : host
            if let sidebar {
                try save(await drawWindow(shown, sidebar: sidebar), "\(name)-\(style.name)")
                continue
            }
            try write(shown, "\(name)-\(style.name)")
            // What is below the fold, for sheets that scroll.
            if case .whole = height { continue }
            guard let scroll = outerScrollView(host), let document = scroll.documentView, !(document is NSTableView),
                  document.frame.height > scroll.contentView.bounds.height - scroll.contentInsets.bottom + 8 else { continue }
            document.scroll(NSPoint(x: 0, y: document.isFlipped ? document.frame.height : 0))
            await settle(host)
            try write(shown, "\(name)Lower-\(style.name)")
        }
    }

    /// The question that a view has put up as a sheet.
    static func takeSheet(_ name: String, then: @MainActor () async -> Void, _ make: @MainActor () -> some View) async throws {
        for style in styles {
            let window = window(style.appearance, titled: true)
            window.contentView = NSHostingView(rootView: AnyView(make()))
            window.setContentSize(NSSize(width: 760, height: 500))
            window.orderBack(nil)
            defer { close(window) }
            await settle(window.contentView)
            await then()
            for _ in 0..<100 where window.attachedSheet == nil { try await Task.sleep(for: .milliseconds(20)) }
            let sheet = try #require(window.attachedSheet, "\(name) did not come up")
            defer { window.endSheet(sheet) }
            await settle(sheet.contentView)
            try write(#require(sheet.contentView), "\(name)-\(style.name)")
        }
    }

    static func take(_ name: String, _ make: @MainActor () -> NSAlert) async throws {
        for style in styles {
            let alert = make()
            alert.window.appearance = NSAppearance(named: style.appearance)
            alert.layout()
            await settle(alert.window.contentView)
            try write(#require(alert.window.contentView), "\(name)-\(style.name)")
        }
    }

    private static func window(_ appearance: NSAppearance.Name, titled: Bool) -> NSWindow {
        let window = Studio(contentRect: NSRect(x: -20_000, y: -20_000, width: 400, height: 400),
                            styleMask: titled ? [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView] : [.borderless],
                            backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.animationBehavior = .none
        window.appearance = NSAppearance(named: appearance)
        return window
    }

    /// Gives `.task`, tables and disclosure groups time to finish.
    private static func settle(_ view: NSView?) async {
        for _ in 0..<12 {
            view?.layoutSubtreeIfNeeded()
            try? await Task.sleep(for: .milliseconds(25))
        }
    }

    private static func outerScrollView(_ view: NSView) -> NSScrollView? {
        var level = [view]
        while !level.isEmpty {
            if let found = level.lazy.compactMap({ $0 as? NSScrollView }).first(where: { $0.frame.height > 60 }) { return found }
            level = level.flatMap(\.subviews)
        }
        return nil
    }

    /// Glass is not drawn without a screen: it comes out blank, with everything that is on it. The
    /// platters under the toolbar are left out, and the sidebar is drawn by itself and put in its place.
    private static func drawWindow(_ window: NSView, sidebar: AnyView) async throws -> NSBitmapImageRep {
        let glass = all(in: window) { view in
            ["GlassEffectView", "ToolbarPlatter", "SplitViewShadow", "BlurryAlleyway"].contains { view.className.contains($0) }
        }
        let column = glass.lazy.compactMap { first(NSScrollView.self, in: $0) }.first
        for view in glass { view.isHidden = true }
        let picture = try bitmap(window, background: .windowBackgroundColor)
        for view in glass { view.isHidden = false }
        guard let column else { return picture }
        var frame = column.convert(column.bounds, to: window)
        if window.isFlipped { frame.origin.y = window.bounds.height - frame.maxY }
        // Below the window's buttons.
        frame.size.height -= 44
        let studio = Self.window(window.effectiveAppearance.name, titled: false)
        defer { close(studio) }
        studio.contentView = NSHostingView(rootView: sidebar)
        studio.setContentSize(frame.size)
        await settle(studio.contentView)
        let shown = try bitmap(#require(studio.contentView))
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: picture)
        shown.draw(in: frame)
        window.effectiveAppearance.performAsCurrentDrawingAppearance {
            NSColor.separatorColor.setFill()
            NSRect(x: frame.maxX, y: 0, width: 1, height: window.bounds.height).fill()
        }
        NSGraphicsContext.restoreGraphicsState()
        return picture
    }

    private static func all(in view: NSView, where matches: (NSView) -> Bool) -> [NSView] {
        view.subviews.flatMap { matches($0) ? [$0] : all(in: $0, where: matches) }
    }

    private static func first<View: NSView>(_ type: View.Type, in view: NSView) -> View? {
        for child in view.subviews {
            if let found = child as? View ?? first(type, in: child) { return found }
        }
        return nil
    }

    private static func bitmap(_ view: NSView, background: NSColor = .clear) throws -> NSBitmapImageRep {
        let size = view.bounds.size
        let picture = try #require(NSBitmapImageRep(
            bitmapDataPlanes: nil, pixelsWide: Int(size.width * 2), pixelsHigh: Int(size.height * 2), bitsPerSample: 8,
            samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0))
        picture.size = size
        view.effectiveAppearance.performAsCurrentDrawingAppearance {
            NSGraphicsContext.saveGraphicsState()
            NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: picture)
            background.setFill()
            NSRect(origin: .zero, size: size).fill()
            NSGraphicsContext.restoreGraphicsState()
            view.cacheDisplay(in: view.bounds, to: picture)
        }
        return picture
    }

    private static func write(_ view: NSView, _ name: String) throws {
        try save(bitmap(view, background: .windowBackgroundColor), name)
    }

    private static func save(_ picture: NSBitmapImageRep, _ name: String) throws {
        let folder = try #require(folder)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try #require(picture.representation(using: .png, properties: [:])).write(to: folder.appending(path: name + ".png"))
    }
}
