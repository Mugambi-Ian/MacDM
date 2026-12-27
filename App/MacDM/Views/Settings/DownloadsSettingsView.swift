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
                Stepper(value: model.fixedConnections, in: SettingsRange.connections) {
                    LabeledContent("Connections per download") { number(model.settings.defaultConnectionPolicy.maximum) }
                }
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
            Stepper(value: model.setting(\.maxRunningJobs, in: SettingsRange.runningJobs),
                    in: SettingsRange.runningJobs) {
                LabeledContent("Simultaneous downloads") { limit(model.settings.maxRunningJobs) }
            }
            Stepper(value: model.setting(\.maxTotalConnections, in: SettingsRange.totalConnections),
                    in: SettingsRange.totalConnections, step: 8) {
                LabeledContent("Total connection budget") { limit(model.settings.maxTotalConnections) }
            }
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
            CommittedField(title: "Proxy", value: model.settings.proxy, prompt: Text("System proxy")) { text in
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
        Stepper(value: model.setting(keyPath, in: range), in: range, step: 5) {
            LabeledContent(title) { Text("\(model.settings[keyPath: keyPath]) seconds").monospacedDigit() }
        }
    }

    private func number(_ value: Int) -> some View {
        Text(value, format: .number).monospacedDigit()
    }

    private func limit(_ value: Int) -> some View {
        Text(value == 0 ? String(localized: "Unlimited") : value.formatted()).monospacedDigit()
    }
}
