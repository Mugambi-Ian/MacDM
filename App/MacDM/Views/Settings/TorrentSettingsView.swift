import MacDMModels
import MacDMTorrent
import SwiftUI

/// Settings > Torrents (spec/13 section 10.4).
struct TorrentSettingsView: View {
    let model: AppModel
    @State private var forwarding: PortForwardingStatus?
    @State private var uploadLimit = ""
    @State private var uploadUnit = SpeedUnit.kilobytes

    var body: some View {
        Form {
            incoming
            peers
            upload
        }
        .formStyle(.grouped)
        .task {
            while !Task.isCancelled {
                forwarding = await model.queue.portForwarding()
                try? await Task.sleep(for: .seconds(1))
            }
        }
        .onAppear {
            let limit = model.settings.torrentUploadLimit
            guard limit > 0 else { return }
            uploadUnit = limit >= SpeedUnit.megabytes.rawValue ? .megabytes : .kilobytes
            uploadLimit = (Double(limit) / Double(uploadUnit.rawValue)).formatted(.number.grouping(.never))
        }
    }

    private var incoming: some View {
        Section("Incoming Connections") {
            Toggle("Accept incoming connections", isOn: model.setting(\.torrentListenEnabled))
            HStack {
                CommittedField(title: "Port", value: String(model.settings.torrentPort)) { model.setTorrentPort($0) }
                Button("Randomise") { model.randomiseTorrentPort() }
            }
            .disabled(!model.settings.torrentListenEnabled)
            Toggle("Forward the port automatically", isOn: model.setting(\.torrentPortForwarding))
                .disabled(!model.settings.torrentListenEnabled)
            if let forwarding {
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
            Picker("Encryption", selection: model.setting(\.torrentEncryption)) {
                Text("Prefer").tag(TorrentEncryption.prefer)
                Text("Require").tag(TorrentEncryption.require)
                Text("Off").tag(TorrentEncryption.off)
            }
            note(Self.encryptionNote)
            Stepper(value: model.setting(\.torrentMaxPeersPerTorrent, in: SettingsRange.torrentPeers),
                    in: SettingsRange.torrentPeers, step: 5) {
                LabeledContent("Peers for each torrent") { number(model.settings.torrentMaxPeersPerTorrent) }
            }
            Stepper(value: model.setting(\.torrentMaxPeersTotal, in: SettingsRange.torrentPeersTotal),
                    in: SettingsRange.torrentPeersTotal, step: 10) {
                LabeledContent("Peers for all torrents") { number(model.settings.torrentMaxPeersTotal) }
            }
            Toggle("Find peers without a tracker (DHT)", isOn: model.setting(\.torrentDHTEnabled))
            note(String(localized: "DHT finds peers without a tracker by contacting other BitTorrent users, including three public bootstrap servers the first time."))
            Toggle("Exchange peers with other peers", isOn: model.setting(\.torrentPEXEnabled))
            Toggle("Find peers on the local network", isOn: model.setting(\.torrentLSDEnabled))
            note(String(localized: "Tells other BitTorrent apps on your network which torrents you have. macOS may ask for access to the local network."))
            Toggle("Use uTP where a peer supports it", isOn: model.setting(\.torrentUTPEnabled))
            note(String(localized: "uTP slows down when other traffic needs the connection. Without it, only TCP is used."))
        }
    }

    private var upload: some View {
        Section("Upload and Seeding") {
            LabeledContent("Upload limit") {
                HStack {
                    TextField("Upload limit", text: $uploadLimit, prompt: Text("None"))
                        .labelsHidden()
                        .accessibilityLabel("Upload limit")
                        .frame(width: 90)
                        .onSubmit(saveUploadLimit)
                    Picker("Unit", selection: $uploadUnit) {
                        ForEach(SpeedUnit.allCases, id: \.self) { Text($0.title).tag($0) }
                    }
                    .labelsHidden()
                    .fixedSize()
                    .onChange(of: uploadUnit) { if !uploadLimit.isEmpty { saveUploadLimit() } }
                }
            }
            .onDisappear(perform: saveUploadLimit)
            Stepper(value: model.setting(\.torrentUploadSlots, in: SettingsRange.torrentUploadSlots),
                    in: SettingsRange.torrentUploadSlots) {
                LabeledContent("Upload slots for each torrent") { number(model.settings.torrentUploadSlots) }
            }
            SeedingPicker(title: "Seed finished torrents", offersDefault: false, choice: Binding(
                get: { SeedingChoice(model.settings.torrentSeedPolicy) },
                set: { choice in model.setting(\.torrentSeedPolicy).wrappedValue = choice.policy ?? .default }))
        }
    }

    private func saveUploadLimit() {
        if let limit = SettingsRange.uploadLimit(uploadLimit, uploadUnit) {
            model.setting(\.torrentUploadLimit).wrappedValue = limit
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

    private func number(_ value: Int) -> some View {
        Text(value, format: .number).monospacedDigit()
    }
}
