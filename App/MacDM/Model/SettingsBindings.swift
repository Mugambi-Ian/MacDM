import Foundation
import MacDMModels
import SwiftUI

/// Every control in Settings writes through here, and the change applies at once (spec/05 section 10).
extension AppModel {
    func setting<Value: Equatable & Sendable>(_ keyPath: WritableKeyPath<Settings, Value> & Sendable) -> Binding<Value> {
        Binding {
            self.settings[keyPath: keyPath]
        } set: { new in
            guard new != self.settings[keyPath: keyPath] else { return }
            self.updateSettings { $0[keyPath: keyPath] = new }
        }
    }

    func setting(_ keyPath: WritableKeyPath<Settings, Int> & Sendable, in range: ClosedRange<Int>) -> Binding<Int> {
        let plain = setting(keyPath)
        return Binding {
            plain.wrappedValue
        } set: { new in
            plain.wrappedValue = min(max(new, range.lowerBound), range.upperBound)
        }
    }

    /// The slider works in `Double`.
    var adaptiveStartSlider: Binding<Double> {
        let plain = setting(\.adaptiveStart, in: SettingsRange.adaptiveStart)
        return Binding {
            Double(plain.wrappedValue)
        } set: { new in
            if new.isFinite { plain.wrappedValue = Int(min(max(new, 1), 32).rounded()) }
        }
    }

    var usesAdaptiveConnections: Binding<Bool> {
        Binding {
            if case .adaptive = self.settings.defaultConnectionPolicy { true } else { false }
        } set: { adaptive in
            guard adaptive != self.usesAdaptiveConnections.wrappedValue else { return }
            self.updateSettings {
                $0.defaultConnectionPolicy = adaptive ? .default : .fixed($0.adaptiveStart)
            }
        }
    }

    var fixedConnections: Binding<Int> {
        Binding {
            self.settings.defaultConnectionPolicy.maximum
        } set: { new in
            guard case .fixed = self.settings.defaultConnectionPolicy else { return }
            let count = min(max(new, 1), ConnectionPolicy.maximumConnections)
            self.updateSettings { $0.defaultConnectionPolicy = .fixed(count) }
        }
    }

    /// An empty field goes back to MacDM's own.
    func setUserAgent(_ text: String) {
        let cleaned = text.filter { !$0.isNewline }.trimmingCharacters(in: .whitespaces)
        setting(\.userAgent).wrappedValue = cleaned.isEmpty ? Settings().userAgent : cleaned
    }

    /// Commas, semicolons, or white space between hosts.
    func setProxyBypass(_ text: String) {
        setting(\.proxyBypass).wrappedValue =
            text.split { $0 == "," || $0 == ";" || $0.isWhitespace }.map(String.init)
    }

    func setDownloadDirectory(_ path: String) {
        setting(\.downloadDirectory).wrappedValue =
            path.count > 1 && path.hasSuffix("/") ? String(path.dropLast()) : path
    }

    // MARK: Torrents

    /// Returns what is wrong when nothing was saved.
    func setTorrentPort(_ text: String) -> String? {
        guard let port = Int(text.trimmingCharacters(in: .whitespaces)), SettingsRange.torrentPort.contains(port) else {
            return String(localized: "Enter a port from 1024 to 65535.")
        }
        setting(\.torrentPort).wrappedValue = port
        return nil
    }

    func randomiseTorrentPort() {
        setting(\.torrentPort).wrappedValue = Int.random(in: SettingsRange.randomPort)
    }

    // MARK: Proxy

    /// Saves a proxy address. A password written into it goes to the secret store, never into the
    /// settings. Returns what to tell the owner when nothing was saved.
    @discardableResult
    func setProxy(_ text: String) -> String? {
        guard let input = ProxyInput(text) else {
            return String(localized: "Enter an address such as http://proxy.example.com:8080 or socks5://127.0.0.1:1080.")
        }
        // Clearing the proxy also forgets its password.
        if input.password != nil || (input.address.isEmpty && !settings.proxy.isEmpty) {
            if let message = storeProxyPassword(input.password) { return message }
        }
        setting(\.proxy).wrappedValue = input.address
        return nil
    }

    /// Empty removes the password. Returns what to tell the owner when it was not saved.
    @discardableResult
    func setProxyPassword(_ text: String) -> String? {
        let value = text.isEmpty ? nil : text
        guard value != proxyPassword else { return nil }
        if let message = storeProxyPassword(value) { return message }
        settingsDidChangeOutsideTheStore()
        return nil
    }

    var proxyPassword: String? { try? support.secrets.get(.proxyPassword) }

    private func storeProxyPassword(_ value: String?) -> String? {
        do {
            try support.secrets.set(value, for: .proxyPassword)
            return nil
        } catch {
            return String(localized: "The password could not be saved. Try again.")
        }
    }

    private func settingsDidChangeOutsideTheStore() {
        let queue = queue
        Task { await queue.settingsDidChange() }
    }
}

enum SettingsRange {
    static let connections = 1...ConnectionPolicy.maximumConnections
    static let adaptiveStart = 1...ConnectionPolicy.usualMaximum
    static let runningJobs = 0...100
    static let totalConnections = 0...1_024
    static let connectTimeout = 5...120
    static let readIdleTimeout = 10...600
    static let stallTimeout = 30...3_600
    static let removeAfterDays = 0...3_650
    static let torrentPeers = 1...500
    static let torrentPeersTotal = 1...2_000
    static let torrentUploadSlots = 1...50
    static let torrentQueue = 0...1_000
    /// Below are ports that need privileges.
    static let torrentPort = 1_024...65_535
    /// The range that no service is registered in.
    static let randomPort = 49_152...65_535

    /// Bytes a second; 0 for an empty field. nil: not a number.
    static func uploadLimit(_ text: String, _ unit: SpeedUnit) -> Int64? {
        text.trimmingCharacters(in: .whitespaces).isEmpty ? 0 : unit.bytesPerSecond(text)
    }
}

/// A proxy address split from its password.
struct ProxyInput: Equatable {
    /// Empty: use the system proxy.
    var address: String
    var password: String?

    /// nil when the text is not a proxy address. Anything after the host is refused, so that a
    /// password with a `/`, `?`, or `#` in it can never be mistaken for one and stored in the open.
    init?(_ text: String) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            address = ""
            return
        }
        guard var parts = URLComponents(string: trimmed),
              ["http", "https", "socks5"].contains(parts.scheme?.lowercased()),
              parts.host?.isEmpty == false, parts.path.isEmpty || parts.path == "/",
              parts.query == nil, parts.fragment == nil else { return nil }
        password = parts.password.flatMap { $0.isEmpty ? nil : $0 }
        parts.password = nil
        guard let clean = parts.string else { return nil }
        address = clean
    }
}
