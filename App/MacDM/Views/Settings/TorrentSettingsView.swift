import MacDMModels
import MacDMTorrent
import SwiftUI

/// Settings > Torrents (spec/13 section 10.4).
struct TorrentSettingsView: View {
    let model: AppModel
    @State private var status: TorrentSettingsModel
    @State private var bannedSelection: Set<String> = []
    @State private var isResetting = false

    init(model: AppModel) {
        self.model = model
        _status = State(initialValue: TorrentSettingsModel(app: model))
    }

    var body: some View {
        Form {
            incoming
            peers
            upload
            queue
            files
            watchFolder
            blocklist
            banned
            proxy
            statistics
        }
        .formStyle(.grouped)
        .task {
            while !Task.isCancelled {
                await status.refresh()
                try? await Task.sleep(for: .seconds(1))
            }
        }
    }

    private var incoming: some View {
        Section("Incoming Connections") {
            Toggle("Accept incoming connections", isOn: model.setting(\.torrentListenEnabled))
            HStack {
                CommittedField(title: "Port", value: String(model.settings.torrentPort)) { model.setTorrentPort($0) }
                Button("Randomize") { model.randomiseTorrentPort() }
            }
            .disabled(!model.settings.torrentListenEnabled)
            Toggle("Forward the port automatically", isOn: model.setting(\.torrentPortForwarding))
                .disabled(!model.settings.torrentListenEnabled)
            if let forwarding = status.forwarding {
                LabeledContent("Router") {
                    VStack(alignment: .trailing) {
                        Text(Self.describe(forwarding))
                            .accessibilityIdentifier("torrents.forwarding")
                        if let error = forwarding.lastError {
                            Text(error).font(.caption).foregroundStyle(.secondary)
                        }
                    }
                }
            }
        }
    }

    private var peers: some View {
        Section("Peers") {
            Picker(selection: model.setting(\.torrentEncryption)) {
                Text("Prefer").tag(TorrentEncryption.prefer)
                Text("Require").tag(TorrentEncryption.require)
                Text("Off").tag(TorrentEncryption.off)
            } label: {
                Text("Encryption")
                Text(Self.encryptionNote)
            }
            NumberField(title: "Peers for each torrent", value: model.setting(\.torrentMaxPeersPerTorrent), range: SettingsRange.torrentPeers, step: 5)
            NumberField(title: "Peers for all torrents", value: model.setting(\.torrentMaxPeersTotal), range: SettingsRange.torrentPeersTotal, step: 10)
            Toggle(isOn: model.setting(\.torrentDHTEnabled)) {
                Text("Find peers without a tracker (DHT)")
                Text("DHT finds peers without a tracker by contacting other BitTorrent users, including three public bootstrap servers the first time.")
            }
            Toggle("Exchange peers with other peers", isOn: model.setting(\.torrentPEXEnabled))
            Toggle(isOn: model.setting(\.torrentLSDEnabled)) {
                Text("Find peers on the local network")
                Text("Tells other BitTorrent apps on your network which torrents you have. macOS may ask for access to the local network.")
            }
            Toggle(isOn: model.setting(\.torrentUTPEnabled)) {
                Text("Use uTP where a peer supports it")
                Text("uTP slows down when other traffic needs the connection. Without it, only TCP is used.")
            }
        }
    }

    private var upload: some View {
        Section("Upload and Seeding") {
            SpeedLimitField(title: "Upload limit", limit: model.settings.torrentUploadLimit) {
                model.setting(\.torrentUploadLimit).wrappedValue = $0 ?? 0
            }
            NumberField(title: "Upload slots for each torrent", value: model.setting(\.torrentUploadSlots), range: SettingsRange.torrentUploadSlots)
            SeedingPicker(title: "Seed finished torrents", offersDefault: false, choice: Binding(
                get: { SeedingChoice(model.settings.torrentSeedPolicy) },
                set: { choice in model.setting(\.torrentSeedPolicy).wrappedValue = choice.policy ?? .default }))
        }
    }

    private var queue: some View {
        Section("Queue") {
            limit("Active downloads", \.torrentMaxActiveDownloads)
            limit("Active seeds", \.torrentMaxActiveSeeds)
            limit("Active torrents in all", \.torrentMaxActive)
            Toggle(isOn: model.setting(\.torrentIgnoreSlow)) {
                Text("Do not count slow torrents")
                Text("Torrents above a limit wait. Force Start runs one anyway.")
            }
        }
    }

    private func limit(_ title: LocalizedStringKey, _ keyPath: WritableKeyPath<Settings, Int> & Sendable) -> some View {
        NumberField(title: title, value: model.setting(keyPath), range: SettingsRange.torrentQueue, zero: String(localized: "Unlimited"))
    }

    private var files: some View {
        Section("Files") {
            Picker("Disk space", selection: model.setting(\.torrentPreallocation)) {
                Text("Taken as data arrives").tag(TorrentPreallocation.sparse)
                Text("Reserved at the start").tag(TorrentPreallocation.full)
            }
            Toggle("Add “.part” to the names of unfinished files", isOn: model.setting(\.torrentPartSuffix))
        }
    }

    private var watchFolder: some View {
        Section("Watch Folder") {
            LabeledContent("Add torrent files from") {
                HStack {
                    if model.settings.torrentWatchFolder.isEmpty {
                        Text("Off").foregroundStyle(.secondary)
                    } else {
                        FolderLabel(path: model.settings.torrentWatchFolder)
                        Button("Turn Off") { status.turnOffWatchFolder() }
                    }
                    Button("Choose…") { Task { await status.chooseWatchFolder() } }
                }
            }
            Toggle("Delete the torrent file after adding", isOn: model.setting(\.torrentWatchFolderDeletes))
                .disabled(model.settings.torrentWatchFolder.isEmpty)
            ForEach(model.watchFolderProblems) { problem in
                Label {
                    VStack(alignment: .leading) {
                        Text(problem.title).lineLimit(1).truncationMode(.middle)
                        Text("\(problem.message) \(Format.ago(problem.date, now: RelativeClock.shared.now))")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                } icon: {
                    Image(systemName: "exclamationmark.triangle").foregroundStyle(.orange)
                }
                .accessibilityElement(children: .combine)
            }
            if !model.watchFolderProblems.isEmpty {
                Button("Clear List") { model.watchFolderProblems = [] }
            }
        }
    }

    private var blocklist: some View {
        Section("Blocklist") {
            Toggle("Block the addresses in a list", isOn: model.setting(\.torrentBlocklistEnabled))
            CommittedField(title: "Address", value: model.settings.torrentBlocklistURL, prompt: Text("None"),
                           note: Text("With an address, the list is downloaded from there once a week.")) { status.setBlocklistAddress($0) }
            VStack(alignment: .leading, spacing: 2) {
                ForEach(status.blocklistLines, id: \.self) { Text($0) }
            }
            .font(.callout)
            .monospacedDigit()
            .accessibilityElement(children: .combine)
            .accessibilityIdentifier("torrents.blocklist")
            HStack {
                Button("Import File…") { Task { await status.importBlocklist() } }
                Button("Update Now") { Task { await status.updateBlocklist() } }
                    .disabled(model.settings.torrentBlocklistURL.isEmpty)
                Button("Remove List") { Task { await status.removeBlocklist() } }
                    .disabled(status.blocklist.rangeCount == 0 && status.blocklist.lastError == nil)
                if status.isUpdating { ProgressView().controlSize(.small) }
            }
            .disabled(status.isUpdating)
        }
    }

    private var banned: some View {
        Section("Banned Peers") {
            LabeledContent {
                if status.banned.isEmpty {
                    Text("None")
                } else {
                    Button("Unban") {
                        let chosen = bannedSelection
                        bannedSelection = []
                        Task { await status.unban(chosen) }
                    }
                    .disabled(bannedSelection.isEmpty)
                }
            } label: {
                Text("Banned addresses")
                Text("Peers you ban are kept out of all torrents until you remove them here. Peers that send wrong data three times are kept out until MacDM quits.")
            }
            if !status.banned.isEmpty {
                List(status.banned, selection: $bannedSelection) { peer in
                    LabeledContent(peer.address) { Text(Format.ago(peer.bannedAt, now: RelativeClock.shared.now)) }
                }
                .frame(height: 110)
                .accessibilityLabel("Banned Peers")
            }
        }
    }

    private var proxy: some View {
        Section("Proxy") {
            Toggle(isOn: model.setting(\.torrentUseProxy)) {
                Text("Use the proxy from Settings > Downloads for torrents")
                if let text = model.settings.torrentProxyNote { Text(text) }
            }
        }
    }

    private var statistics: some View {
        Section("Statistics") {
            Grid(alignment: .trailing, horizontalSpacing: 24, verticalSpacing: 4) {
                GridRow {
                    Text(verbatim: "").gridColumnAlignment(.leading)
                    Text("Since MacDM opened")
                    Text("All time")
                }
                .foregroundStyle(.secondary)
                ForEach(status.statisticsLines) { line in
                    GridRow {
                        Text(line.title)
                        Text(line.session)
                        Text(line.total)
                    }
                    .accessibilityElement(children: .ignore)
                    .accessibilityLabel(line.title)
                    .accessibilityValue("\(line.session) since MacDM opened, \(line.total) in all")
                }
            }
            .monospacedDigit()
            HStack {
                if let since = status.statistics?.since {
                    note(String(localized: "Counted since \(since.formatted(date: .long, time: .omitted))."))
                }
                Spacer()
                Button("Reset…") { isResetting = true }
            }
            .confirmationDialog("Reset the torrent statistics?", isPresented: $isResetting) {
                Button("Reset", role: .destructive) { Task { await status.resetStatistics() } }
                Button("Cancel", role: .cancel) {}
            } message: {
                Text("Both columns start again at zero. This cannot be undone.")
            }
        }
    }

    /// `TorrentEncryption.helpText`, where the string catalog can see it.
    static var encryptionNote: String {
        String(localized: "Encryption hides torrent traffic from simple filtering. It does not make downloads anonymous.")
    }

    static func describe(_ status: PortForwardingStatus) -> String {
        switch status.state {
        case .off: String(localized: "Off")
        case .searching: String(localized: "Asking your router…")
        case .forwarded: String(localized: "Forwarded by your router (\(status.method?.rawValue ?? "?"))")
        case .notForwarded: String(localized: "Not forwarded")
        case .notAllowed: String(localized: "Not allowed. Turn on Local Network for MacDM in System Settings > Privacy & Security.")
        }
    }

    private func note(_ text: String) -> some View {
        Text(text).font(.caption).foregroundStyle(.secondary)
    }
}
