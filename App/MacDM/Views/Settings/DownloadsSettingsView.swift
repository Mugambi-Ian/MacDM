import MacDMModels
import SwiftUI

struct DownloadsSettingsView: View {
    let model: AppModel
    @State private var password = ""

    var body: some View {
        Form {
            connections
            queue
            server
            proxy
        }
        .formStyle(.grouped)
        .onAppear { password = model.proxyPassword ?? "" }
    }

    private var connections: some View {
        Section("Connections") {
            Picker("Default connections", selection: model.usesAdaptiveConnections) {
                Text("Adaptive").tag(true)
                Text("Fixed").tag(false)
            }
            .pickerStyle(.segmented)
            if !model.usesAdaptiveConnections.wrappedValue {
                NumberField(title: "Connections per download", value: model.fixedConnections, range: SettingsRange.connections)
            }
            NumberField(title: "Most connections when adaptive", value: model.setting(\.adaptiveMaximum, in: SettingsRange.connections),
                        range: SettingsRange.connections, step: 8)
            if model.settings.adaptiveMaximum > ConnectionPolicy.usualMaximum {
                Text("More than 32 are opened only where each step up to them makes the download faster, and are closed again when they stop doing so. Some servers block an address that opens many connections.")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }
            LabeledContent("Adaptive start") {
                HStack {
                    Slider(value: model.adaptiveStartSlider, in: 1...32, step: 1) { Text("Adaptive start") }
                        .labelsHidden()
                    number(model.settings.adaptiveStart).frame(width: 24, alignment: .trailing)
                }
            }
        }
    }

    private var queue: some View {
        Section("Queue") {
            NumberField(title: "Simultaneous downloads", value: model.setting(\.maxRunningJobs), range: SettingsRange.runningJobs,
                        zero: String(localized: "Unlimited"))
            NumberField(title: "Total connection budget", value: model.setting(\.maxTotalConnections), range: SettingsRange.totalConnections,
                        step: 8, zero: String(localized: "Unlimited"))
        }
    }

    private var server: some View {
        Section("Server") {
            CommittedField(title: "User-Agent", value: model.settings.userAgent) {
                model.setUserAgent($0)
                return nil
            }
            seconds("Connection timeout", \.connectTimeout, SettingsRange.connectTimeout)
            seconds("Read timeout", \.readIdleTimeout, SettingsRange.readIdleTimeout)
        }
    }

    private var proxy: some View {
        Section("Proxy") {
            CommittedField(title: "Proxy", value: model.settings.proxy, prompt: Text("System proxy"),
                           note: model.settings.downloadProxyNote.map { Text($0) }) { text in
                let message = model.setProxy(text)
                password = model.proxyPassword ?? ""
                return message
            }
            CommittedField(title: "Proxy password", value: password, isSecure: true) { text in
                let message = model.setProxyPassword(text)
                password = model.proxyPassword ?? ""
                return message
            }
            CommittedField(title: "Bypass proxy for", value: model.settings.proxyBypass.joined(separator: ", "),
                           prompt: Text("Host names, separated by commas")) {
                model.setProxyBypass($0)
                return nil
            }
        }
    }

    private func seconds(_ title: LocalizedStringKey, _ keyPath: WritableKeyPath<Settings, Int> & Sendable,
                         _ range: ClosedRange<Int>) -> some View {
        NumberField(title: title, value: model.setting(keyPath), range: range, step: 5, unit: "seconds")
    }

    private func number(_ value: Int) -> some View {
        Text(value, format: .number).monospacedDigit()
    }
}
