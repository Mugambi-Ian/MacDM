import AppKit
import MacDMModels
import Observation

/// The state behind the Capture tab. The token lives here only, and only while the tab is open.
@Observable @MainActor
final class CaptureSettingsModel {
    /// The browsers of decision D9, with the name each one reports. Arc cannot be told from Chrome.
    static let browsers = ["Chrome", "Brave", "Edge", "Arc", "Safari"]

    private(set) var status = CaptureListenerStatus()
    private(set) var token: String?
    private(set) var revealsToken = false
    private(set) var portMessage: String?
    private(set) var tokenMessage: String?
    /// Below "Copy Pairing Token".
    private(set) var copyMessage: String?

    @ObservationIgnored private let app: AppModel
    @ObservationIgnored private let control: any CaptureControlling
    @ObservationIgnored private let copySecret: @MainActor (String) -> Void

    init(app: AppModel, control: any CaptureControlling,
         copySecret: @escaping @MainActor (String) -> Void = CaptureSettingsModel.copyConcealed) {
        self.app = app
        self.control = control
        self.copySecret = copySecret
    }

    func refresh() async {
        status = await control.status()
        guard status.problem != .unavailable else { return }
        if token == nil { token = try? await control.token() }
    }

    /// Forgets the token when the tab goes away.
    func hide() {
        revealsToken = false
        token = nil
    }

    // MARK: Listener

    var statusText: String {
        if status.problem == .unavailable { return String(localized: "Not available in this build") }
        if let port = status.port { return String(localized: "Listening on port \(String(port))") }
        if !app.settings.captureAPIEnabled { return String(localized: "Off") }
        if case .portInUse(let port) = status.problem { return Self.inUse(port) }
        return String(localized: "Not running")
    }

    func setEnabled(_ on: Bool) async {
        app.setting(\.captureAPIEnabled).wrappedValue = on
        let problem = await control.apply(enabled: on, port: app.settings.captureAPIPort)
        portMessage = message(for: problem)
        status = await control.status()
        if on, token == nil { token = try? await control.token() }
    }

    /// The setting changes only once the server has the new port, so that a taken port leaves both
    /// on the old one.
    @discardableResult
    func commitPort(_ text: String) async -> Bool {
        guard let port = PortInput.port(text) else {
            portMessage = String(localized: "Enter a port from 1024 to 65535.")
            return false
        }
        if app.settings.captureAPIEnabled {
            let problem = await control.apply(enabled: true, port: port)
            status = await control.status()
            // Without a server there is nothing to disagree with.
            if let problem, problem != .unavailable {
                portMessage = message(for: problem)
                return false
            }
        }
        portMessage = nil
        app.setting(\.captureAPIPort).wrappedValue = port
        return true
    }

    private static func inUse(_ port: Int) -> String {
        String(localized: "Port \(String(port)) is in use")
    }

    private func message(for problem: CaptureProblem?) -> String? {
        switch problem {
        case .portInUse(let port): Self.inUse(port)
        case .failed: String(localized: "The browser connection could not be started. Try another port.")
        case .unavailable, nil: nil
        }
    }

    // MARK: Token

    var shownToken: String {
        guard let token else { return String(localized: "Not available") }
        return revealsToken ? token : TokenMask.mask(token)
    }

    func toggleReveal() {
        revealsToken.toggle()
    }

    func copyToken() async {
        if token == nil { token = try? await control.token() }
        guard let token else {
            copyMessage = String(localized: "The token could not be read.")
            return
        }
        copySecret(token)
        app.desktop?.didWritePasteboard()
        copyMessage = String(localized: "Copied. Paste it into the extension’s options.")
    }

    /// Only after the owner has confirmed: every paired browser stops working.
    func regenerate() async {
        do {
            token = try await control.regenerateToken()
            revealsToken = false
            copyMessage = nil
            tokenMessage = String(localized: "New token made. Pair each browser again.")
        } catch {
            tokenMessage = String(localized: "A new token could not be made. The old one still works.")
        }
    }

    /// Marked as concealed, so that clipboard histories that honour the mark do not keep it.
    static func copyConcealed(_ text: String) {
        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        pasteboard.setString(text, forType: .string)
        pasteboard.setData(Data(), forType: NSPasteboard.PasteboardType("org.nspasteboard.ConcealedType"))
    }

    // MARK: Browsers

    func lastSeenText(_ browser: String, now: Date) -> String {
        if let date = status.lastSeen[browser] {
            let formatter = RelativeDateTimeFormatter()
            formatter.unitsStyle = .full
            let ago = date.distance(to: now) < 60
                ? String(localized: "just now") : formatter.localizedString(for: date, relativeTo: now)
            return String(localized: "Connected (last seen \(ago))")
        }
        if browser == "Arc" { return String(localized: "Shown as Chrome") }
        return String(localized: "Not seen since MacDM opened")
    }

    /// Names the server heard that are not in the list. They come from outside: keep them short.
    var otherBrowsers: [String] {
        status.lastSeen.keys.filter { !Self.browsers.contains($0) }.sorted().prefix(5).map { $0 }
    }

    // MARK: Lists

    /// Returns what to tell the owner about the entries that were left out.
    func setExtensions(_ words: [String]) -> String? {
        let list = ExtensionInput.parse(words.joined(separator: " "))
        app.setting(\.captureExtensions).wrappedValue = list.entries
        guard !list.invalid.isEmpty else { return nil }
        return String(localized: "Left out, not a file type: \(list.invalid.joined(separator: ", "))")
    }

    func setMinimumSize(_ text: String) -> String? {
        guard let bytes = MinimumSizeInput.bytes(text) else {
            return String(localized: "Enter a size in MiB, or leave empty for any size.")
        }
        app.setting(\.captureMinimumSize).wrappedValue = bytes
        return nil
    }

    /// Adds the good entries and returns what to say about the rest.
    func addSites(_ text: String, to list: WritableKeyPath<Settings, [String]> & Sendable) -> String? {
        let parsed = SiteInput.parse(text)
        let present = Set(app.settings[keyPath: list])
        let new = parsed.entries.filter { !present.contains($0) }
        if !new.isEmpty { app.setting(list).wrappedValue = app.settings[keyPath: list] + new }
        guard !parsed.invalid.isEmpty else { return nil }
        return String(localized: "Not a host name: \(parsed.invalid.joined(separator: ", "))")
    }

    func removeSite(_ host: String, from list: WritableKeyPath<Settings, [String]> & Sendable) {
        app.setting(list).wrappedValue.removeAll { $0 == host }
    }

    /// Hosts in both lists. Blocking wins.
    var sitesInBothLists: [String] {
        let blocked = Set(app.settings.captureBlockedSites)
        return app.settings.captureAllowedSites.filter(blocked.contains)
    }

    /// Stored entries, for example imported ones, that no host will ever match.
    static func malformed(_ sites: [String]) -> Set<String> {
        Set(sites.filter { SiteInput.host($0) != $0.lowercased() })
    }
}
