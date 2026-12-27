import MacDMModels
import SwiftUI

/// Something in the panel that the arrow keys can reach.
enum PanelRow: Hashable {
    case offer
    case active(Job.ID)
    case more
    case recent(Job.ID)
    case newDownload, addFromClipboard, pauseAll, resumeAll, limit
    case openApp, settings, quit

    /// In the order they appear.
    static func all(hasOffer: Bool, lists: MenuBarLists) -> [PanelRow] {
        var rows: [PanelRow] = hasOffer ? [.offer] : []
        rows += lists.active.map { .active($0) }
        if lists.moreActive > 0 { rows.append(.more) }
        rows += lists.recent.map { .recent($0) }
        rows += [.newDownload, .addFromClipboard, .pauseAll, .resumeAll, .limit, .openApp, .settings, .quit]
        return rows
    }

    /// One step up or down, staying inside the list. With nothing chosen, the first or last.
    static func step(_ current: PanelRow?, by offset: Int, in rows: [PanelRow]) -> PanelRow? {
        guard let current, let index = rows.firstIndex(of: current) else {
            return offset > 0 ? rows.first : rows.last
        }
        return rows[min(max(index + offset, 0), rows.count - 1)]
    }
}

/// The menu bar panel (spec/06 section 1.2).
struct MenuBarContent: View {
    let model: AppModel
    @Environment(\.openWindow) private var openWindow
    @Environment(\.openSettings) private var openSettings
    @Environment(\.dismiss) private var dismiss
    @State private var highlighted: PanelRow?
    @FocusState private var focused: Bool

    private var lists: MenuBarLists {
        .make(model.order.compactMap { model.boxes[$0]?.row.job }, now: .now)
    }

    var body: some View {
        let lists = lists
        VStack(alignment: .leading, spacing: 8) {
            summary
            if let pending = model.desktop?.offer {
                Divider()
                ClipboardOfferRow(model: model, pending: pending)
                    .modifier(Highlight(on: highlighted == .offer))
            }
            if !lists.active.isEmpty {
                Divider()
                ForEach(lists.active, id: \.self) { activeRow($0) }
                if lists.moreActive > 0 {
                    button("and \(lists.moreActive) more…", .more)
                }
            }
            if !lists.recent.isEmpty {
                Divider()
                Text("Recently Completed")
                    .padding(.horizontal, 4)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                ForEach(lists.recent, id: \.self) { recentRow($0) }
            }
            Divider()
            controls
            Divider()
            footer
        }
        .buttonStyle(.borderless)
        .padding(12)
        .frame(width: 320)
        .focusable()
        .focused($focused)
        .focusEffectDisabled()
        .onAppear {
            highlighted = nil
            focused = true
        }
        .onKeyPress(.upArrow) { move(-1, lists) }
        .onKeyPress(.downArrow) { move(1, lists) }
        .onKeyPress(.return) {
            guard let highlighted else { return .ignored }
            activate(highlighted)
            return .handled
        }
        .onExitCommand { dismiss() }
    }

    private func move(_ offset: Int, _ lists: MenuBarLists) -> KeyPress.Result {
        highlighted = PanelRow.step(highlighted, by: offset,
                                    in: PanelRow.all(hasOffer: model.desktop?.offer != nil, lists: lists))
        return .handled
    }

    private var summary: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(StatusBar.activity(model.summary, timeLeft: model.timeLeft))
                .font(.headline)
                .monospacedDigit()
            if let upload = StatusBar.upload(model.summary) {
                Label(upload, systemImage: "arrow.up")
                    .font(.callout)
                    .monospacedDigit()
                    .foregroundStyle(.secondary)
                    .accessibilityIdentifier("menuBar.upload")
            }
            if model.summary.running > 0, let fraction = model.summary.aggregateFraction {
                ProgressView(value: min(max(fraction, 0), 1))
                    .controlSize(.small)
                    .accessibilityLabel("Overall progress")
            }
        }
        .padding(.horizontal, 4)
    }

    @ViewBuilder
    private func activeRow(_ id: Job.ID) -> some View {
        if let row = model.boxes[id]?.row {
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text(row.job.name)
                        .lineLimit(1)
                        .truncationMode(.middle)
                    ProgressView(value: row.fraction ?? 0)
                        .controlSize(.small)
                        .accessibilityLabel(row.job.name)
                    HStack {
                        Text(row.fraction.map(Format.percent) ?? Format.none)
                        Spacer()
                        Text(verbatim: row.timeLeft.map { "\(Format.speed(row.speed)) · \(Format.timeLeft($0))" } ?? Format.speed(row.speed))
                    }
                    .font(.caption)
                    .monospacedDigit()
                    .foregroundStyle(.secondary)
                }
                Button { activate(.active(id)) } label: { Image(systemName: "pause.fill") }
                    .accessibilityLabel("Pause \(row.job.name)")
            }
            .modifier(Highlight(on: highlighted == .active(id)))
        }
    }

    @ViewBuilder
    private func recentRow(_ id: Job.ID) -> some View {
        if let job = model.boxes[id]?.row.job {
            HStack {
                Text(job.name)
                    .lineLimit(1)
                    .truncationMode(.middle)
                Spacer()
                Button { activate(.recent(id)) } label: { Image(systemName: "folder") }
                    .accessibilityLabel("Show \(job.name) in Finder")
                    .help("Show in Finder")
            }
            .modifier(Highlight(on: highlighted == .recent(id)))
        }
    }

    private var controls: some View {
        VStack(alignment: .leading, spacing: 4) {
            button("New Download…", .newDownload)
            button("Add from Clipboard", .addFromClipboard)
            HStack {
                button("Pause All", .pauseAll, symbol: "pause.fill")
                button("Resume All", .resumeAll, symbol: "play.fill")
            }
            Toggle(isOn: Binding(get: { model.settings.limitEnabled }, set: { _ in model.toggleLimit() })) {
                Group {
                    if model.settings.globalLimit > 0 {
                        Text("Limit Speed (\(Format.speed(Double(model.settings.globalLimit))))")
                    } else {
                        Text("Limit Speed")
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .toggleStyle(.switch)
            .controlSize(.small)
            .modifier(Highlight(on: highlighted == .limit))
        }
    }

    private var footer: some View {
        VStack(alignment: .leading, spacing: 4) {
            button("Open MacDM", .openApp).keyboardShortcut("o")
            button("Settings…", .settings).keyboardShortcut(",")
            button("Quit MacDM", .quit).keyboardShortcut("q")
        }
    }

    private func button(_ title: LocalizedStringKey, _ row: PanelRow, symbol: String? = nil) -> some View {
        Button { activate(row) } label: {
            HStack(spacing: 6) {
                if let symbol { Image(systemName: symbol).accessibilityHidden(true) }
                Text(title)
            }
                .frame(maxWidth: .infinity, alignment: .leading)
                .contentShape(.rect)
        }
        // As dark as the text of a menu; borderless buttons are gray.
        .buttonStyle(.plain)
        .modifier(Highlight(on: highlighted == row))
    }

    private func activate(_ row: PanelRow) {
        switch row {
        case .offer: Task { await model.desktop?.acceptOffer() }
        case .active(let id): model.perform(.pause, on: [id])
        case .recent(let id): model.perform(.showInFinder, on: [id])
        case .more:
            model.sidebar = .active
            openMain()
        case .newDownload:
            openMain()
            model.showAddSheet()
        case .addFromClipboard:
            openMain()
            model.addFromClipboard()
        case .pauseAll: model.pauseAll()
        case .resumeAll: model.resumeAll()
        case .limit: model.toggleLimit()
        case .openApp: openMain()
        case .settings:
            dismiss()
            openSettings()
            NSApplication.shared.activate()
        case .quit: NSApplication.shared.terminate(nil)
        }
    }

    private func openMain() {
        dismiss()
        model.desktop?.allowMainWindow()
        openWindow(id: "main")
        NSApplication.shared.activate()
    }
}

private struct Highlight: ViewModifier {
    let on: Bool

    func body(content: Content) -> some View {
        content
            .padding(.horizontal, 4)
            .background(on ? AnyShapeStyle(.selection.opacity(0.35)) : AnyShapeStyle(.clear),
                        in: .rect(cornerRadius: 5))
    }
}
