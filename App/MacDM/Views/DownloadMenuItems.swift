import MacDMModels
import SwiftUI

/// The Download menu and the context menu, in the order of spec/05 section 3.1. Items that do not
/// apply are disabled, not hidden.
struct DownloadMenuItems: View {
    let model: AppModel
    let ids: Set<Job.ID>
    let items: [ActionItem]
    let inMenuBar: Bool

    var body: some View {
        button("Open", .open)
        button("Show in Finder", .showInFinder, KeyboardShortcut("r", modifiers: [.command, .shift]))
        button("Quick Look", .quickLook)
        Divider()
        button("Resume", .resume, KeyboardShortcut(.return, modifiers: .command))
        button("Pause", .pause, KeyboardShortcut(".", modifiers: .command))
        button("Start Now", .startNow, KeyboardShortcut(.return, modifiers: [.command, .option]))
        // Command-R refreshes while a feed is shown.
        button("Retry", .retry, model.sidebar.feedID == nil ? KeyboardShortcut("r", modifiers: .command) : nil)
        if inMenuBar {
            Button("Resume All") { model.resumeAll() }
                .keyboardShortcut(.return, modifiers: [.command, .shift])
            Button("Pause All") { model.pauseAll() }
                .keyboardShortcut(".", modifiers: [.command, .shift])
        }
        Divider()
        button("Get Info", .getInfo, KeyboardShortcut("i", modifiers: .command))
        button("Copy Link", .copyLink, KeyboardShortcut("c", modifiers: [.command, .shift]))
        button("Copy File Path", .copyPath)
        Divider()
        button("Rename…", .rename)
        button("Move To…", .setLocation)
        Divider()
        button("Update Link…", .updateLink)
        button("Add Mirror…", .addMirror)
        speedLimitMenu
        connectionsMenu
        Divider()
        priorityMenu
        button("Move to Top", .moveTop, KeyboardShortcut(.upArrow, modifiers: [.command, .option]))
        button("Move to Bottom", .moveBottom, KeyboardShortcut(.downArrow, modifiers: [.command, .option]))
        Divider()
        categoryMenu
        Divider()
        torrentMenu
        Divider()
        button("Keep Anyway", .keepAnyway)
        button("Verify Checksum…", .verify)
        button("Extract", .extract)
        button("Extract To…", .extractTo)
        Divider()
        button("Download Again", .downloadAgain)
        // Plain keys only while the table has the focus, so that they still edit text elsewhere.
        button("Remove", .remove, model.isTableFocused ? KeyboardShortcut(.delete, modifiers: []) : nil)
        button("Remove and Move Data to Trash…", .removeAndDelete,
               model.isTableFocused ? KeyboardShortcut(.delete, modifiers: .command) : nil)
        if inMenuBar {
            Divider()
            Toggle("Limit Speed", isOn: Binding(get: { model.settings.limitEnabled }, set: { _ in model.toggleLimit() }))
                .keyboardShortcut("l")
        }
    }

    private func button(_ title: LocalizedStringKey, _ action: JobAction, _ shortcut: KeyboardShortcut? = nil) -> some View {
        Button(title) { model.perform(action, on: ids) }
            .keyboardShortcut(shortcut)
            .disabled(!action.isEnabled(for: items))
    }

    /// A value shared by every selected job, for the check mark.
    private func common<T: Equatable>(_ value: (ActionItem) -> T) -> T? {
        guard let first = items.first.map(value), items.allSatisfy({ value($0) == first }) else { return nil }
        return first
    }

    private func choice(_ title: String, isOn: Bool, action: @escaping () -> Void) -> some View {
        Toggle(title, isOn: Binding(get: { isOn }, set: { _ in action() }))
    }

    private var targets: [Job.ID] { items.map(\.id) }

    private var speedLimitMenu: some View { speedLimitItems(title: "Set Speed Limit") }

    private func speedLimitItems(title: LocalizedStringKey) -> some View {
        Menu(title) {
            let current = common(\.speedLimit)
            choice(String(localized: "None"), isOn: current == .some(nil)) { model.update(targets, .speedLimit(nil)) }
            ForEach(LimitChoices.presets, id: \.self) { limit in
                choice(Format.speed(Double(limit)), isOn: current == .some(limit)) {
                    model.update(targets, .speedLimit(limit))
                }
            }
            Button("Custom…") { model.perform(.speedLimit, on: ids) }
        }
        .disabled(!JobAction.speedLimit.isEnabled(for: items))
    }

    private var connectionsMenu: some View {
        Menu("Connections") {
            let current = common(\.connectionPolicy)
            ForEach(ConnectionChoice.all, id: \.self) { choiceValue in
                choice(choiceValue.title, isOn: current == choiceValue.policy) {
                    model.update(targets, .connectionPolicy(choiceValue.policy))
                }
            }
        }
        .disabled(!JobAction.connections.isEnabled(for: items))
    }

    private var priorityMenu: some View {
        Menu("Priority") {
            let current = common { $0.priority.signum() }
            ForEach([1, 0, -1], id: \.self) { value in
                choice(Format.priority(value), isOn: current == value) { model.setPriority(ids, value) }
            }
        }
        .disabled(!JobAction.priority.isEnabled(for: items))
    }

    private var torrentMenu: some View {
        Menu("Torrent") {
            option("Force Start", .forceStart, isOn: \.isForced)
            button("Start Seeding", .startSeeding)
            button("Stop Seeding", .stopSeeding)
            seedingMenu
            option("Super-Seeding", .superSeeding, isOn: \.superSeeding)
                .help("Shows each piece to one peer at a time, so that a new torrent spreads with little upload.")
            Divider()
            limitMenu
            toggle("Download in Order", \.inOrder)
            toggle("First and Last Pieces First", \.firstAndLastFirst)
            Divider()
            button("Choose Files…", .chooseFiles)
            button("Locate…", .locate)
            button("Check Files", .recheck)
            button("Stop Checking or Moving", .stopFileWork)
            Divider()
            button("Ask Trackers for More Peers", .reannounce)
            Divider()
            button("Copy Magnet Link", .copyMagnet)
            button("Copy Info Hash", .copyInfoHash)
        }
        .disabled(!items.contains { $0.kind == .torrent })
    }

    /// A command that is on or off.
    private func option(_ title: LocalizedStringKey, _ action: JobAction, isOn value: KeyPath<TorrentOptions, Bool>) -> some View {
        Toggle(title, isOn: Binding(get: { common { $0.options?[keyPath: value] } == .some(true) }, set: { _ in model.perform(action, on: ids) }))
            .disabled(!action.isEnabled(for: items))
    }

    private func toggle(_ title: LocalizedStringKey, _ value: WritableKeyPath<TorrentOptions, Bool> & Sendable) -> some View {
        let isOn = common { $0.options?[keyPath: value] } == .some(true)
        return Toggle(title, isOn: Binding(get: { isOn }, set: { _ in model.changeOptions(targets) { $0[keyPath: value] = !isOn } }))
            .disabled(!JobAction.torrentOptions.isEnabled(for: items))
    }

    private var limitMenu: some View {
        Menu("Limit") {
            let upload = common { $0.options?.uploadLimit }
            speedLimitItems(title: "Download Limit")
            Menu("Upload Limit") {
                choice(String(localized: "None"), isOn: upload == .some(nil)) { model.changeOptions(targets) { $0.uploadLimit = nil } }
                ForEach(LimitChoices.presets, id: \.self) { limit in
                    choice(Format.speed(Double(limit)), isOn: upload == .some(limit)) { model.changeOptions(targets) { $0.uploadLimit = limit } }
                }
                Button("Custom…") { model.perform(.uploadLimit, on: ids) }
            }
            Divider()
            toggle("Ignore the Limits for All Downloads", \.ignoresGlobalLimits)
        }
        .disabled(!JobAction.torrentOptions.isEnabled(for: items))
    }

    private var seedingMenu: some View {
        Menu("Seed") {
            let current = common { $0.seedPolicy }
            ForEach(SeedingChoice.menu, id: \.self) { policy in
                choice(SeedingChoice.title(policy), isOn: current == .some(policy)) { model.update(targets, .seedPolicy(policy)) }
            }
        }
        .disabled(!JobAction.torrentOptions.isEnabled(for: items))
    }

    private var categoryMenu: some View {
        Menu("Category") {
            let current = common { $0.autoCategory ? nil : Optional($0.category) }
            ForEach(Category.allCases, id: \.self) { category in
                choice(category.title, isOn: current == .some(category)) { model.setCategory(ids, category) }
            }
            Divider()
            choice(String(localized: "Automatic"), isOn: current == .some(nil)) { model.setCategory(ids, nil) }
        }
        .disabled(!JobAction.category.isEnabled(for: items))
    }
}

/// Adaptive, or a fixed number.
struct ConnectionChoice: Hashable {
    /// 0: adaptive.
    var count: Int

    static let all = [0, 1, 4, 8, 16, 32, 64, 128, 256].map(ConnectionChoice.init)

    var policy: ConnectionPolicy { count == 0 ? .default : .fixed(count) }
    var title: String { count == 0 ? String(localized: "Adaptive") : count.formatted() }

    init(count: Int) { self.count = count }

    init(_ policy: ConnectionPolicy) {
        if case .fixed(let fixed) = policy { count = fixed } else { count = 0 }
    }
}
