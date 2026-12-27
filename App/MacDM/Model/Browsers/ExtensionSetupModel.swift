import AppKit
import MacDMImport
import MacDMModels
import Observation

/// The state behind "Set Up Browser Extension": which browsers there are, how far each one is, and
/// one action for each step. MacDM installs nothing in a browser itself.
@Observable @MainActor
final class ExtensionSetupModel {
    enum Target: Hashable, Identifiable {
        case profile(BrowserProfile)
        /// Installed, but never opened, so it has no profile yet.
        case browser(ChromiumBrowser)
        case safari

        static let safariID = "safari"

        var id: String {
            switch self {
            case .profile(let profile): profile.id
            case .browser(let browser): browser.id
            case .safari: Self.safariID
            }
        }

        var title: String {
            switch self {
            case .profile(let profile): BrowserImportWording.title(profile)
            case .browser(let browser): browser.name
            case .safari: "Safari"
            }
        }

        var browser: ChromiumBrowser? {
            switch self {
            case .profile(let profile): profile.browser
            case .browser(let browser): browser
            case .safari: nil
            }
        }

        var browserName: String { browser?.name ?? "Safari" }
        /// What the extension in it calls itself.
        var reportedName: String { browser?.reportedName ?? "Safari" }
    }

    /// The step that a note belongs to.
    enum Step: Hashable { case page, folder, token, safari }

    private(set) var targets: [Target] = [.safari]
    var selectedID: Target.ID = Target.safariID { didSet { if selectedID != oldValue { notes = [:] } } }
    private(set) var states: [Target.ID: ExtensionDetector.State] = [:]
    private(set) var isLoaded = false
    /// What the last click did, below its button.
    private(set) var notes: [Step: String] = [:]
    /// The browsers that connected while this was open, by the name they report.
    private(set) var newlyConnected: Set<String> = []
    let capture: CaptureSettingsModel

    @ObservationIgnored private let app: AppModel
    @ObservationIgnored private var seenBefore: [String: Date]?
    @ObservationIgnored private let announce: @MainActor (String) -> Void

    init(app: AppModel, control: any CaptureControlling, announce: @escaping @MainActor (String) -> Void = ExtensionSetupModel.post) {
        self.app = app
        self.announce = announce
        capture = CaptureSettingsModel(app: app, control: control)
    }

    var selected: Target { targets.first { $0.id == selectedID } ?? .safari }

    // MARK: Watching

    /// Called again and again while the steps are on screen.
    func refresh() async {
        await capture.refresh()
        noticeConnections()

        let installed = app.support.installedBrowsers()
        let profiles = await app.support.extensions.profiles()
        let found: [Target] = installed.flatMap { browser -> [Target] in
            let own = profiles.filter { $0.browser == browser }
            return own.isEmpty ? [.browser(browser)] : own.map(Target.profile)
        } + [.safari]
        if found != targets { targets = found }
        if !isLoaded || !found.contains(where: { $0.id == selectedID }) { selectedID = found[0].id }

        var states: [Target.ID: ExtensionDetector.State] = [:]
        for target in found {
            if case .profile(let profile) = target { states[target.id] = await app.support.extensions.state(of: profile) }
        }
        if states != self.states { self.states = states }
        isLoaded = true
    }

    func watch() async {
        while !Task.isCancelled {
            await refresh()
            try? await Task.sleep(for: .seconds(2))
        }
        capture.hide()
    }

    private func noticeConnections() {
        let seen = capture.status.lastSeen
        defer { seenBefore = seen }
        guard let seenBefore else { return }
        for name in seen.keys.sorted() where seenBefore[name] == nil && !newlyConnected.contains(name) {
            newlyConnected.insert(name)
            announce(String(localized: "\(name) is connected to MacDM."))
        }
    }

    static func post(_ text: String) {
        guard let window = NSApp.keyWindow else { return }
        NSAccessibility.post(element: window, notification: .announcementRequested, userInfo: [
            .announcement: text, .priority: NSAccessibilityPriorityLevel.high.rawValue,
        ])
    }

    // MARK: Status

    /// The browser as a whole: the extension does not say which profile it is in.
    func isConnected(_ target: Target) -> Bool { capture.status.lastSeen[target.reportedName] != nil }

    var connectedNames: [String] { capture.status.lastSeen.keys.sorted() }

    /// Off, or the port is taken: nothing can connect.
    var captureProblem: String? {
        capture.status.port == nil && isLoaded ? capture.statusText : nil
    }
    var canTurnOnCapture: Bool { !app.settings.captureAPIEnabled && capture.status.problem != .unavailable }

    var extensionText: String {
        switch states[selectedID] {
        case .loaded: String(localized: "Loaded in this profile")
        case .turnedOff: String(localized: "Loaded in this profile, but turned off")
        case .notFound, nil: String(localized: "Not detected")
        }
    }

    var connectionText: String {
        let target = selected
        guard isConnected(target) else { return String(localized: "Not connected yet") }
        // Some browsers cannot be told from Chrome.
        return target.browser?.isMistakenForChrome == true
            ? String(localized: "Connected, shown as Chrome") : String(localized: "Connected")
    }

    // MARK: Steps

    /// One at a time: each step copies something else, so what an earlier one said is no longer so.
    private func note(_ step: Step, _ text: String?) {
        notes = text.map { [step: $0] } ?? [:]
    }

    /// Browsers refuse to be opened at their own pages from outside, or open an empty tab instead.
    /// So the address is copied as well.
    func openExtensionsPage() async {
        guard let browser = selected.browser else { return }
        app.system.copy(browser.extensionsPage)
        app.desktop?.didWritePasteboard()
        var arguments: [String] = []
        if case .profile(let profile) = selected, browser != .arc {
            arguments = ["--profile-directory=\(profile.directoryName)", browser.extensionsPage]
        }
        let opened = await app.system.openApplication(browser.bundleIdentifier, arguments: arguments)
        note(.page, opened
            ? String(localized: "Address copied. If the extensions page is not in front, paste it into the address bar.")
            : String(localized: "\(browser.name) could not be opened. The address is copied: open \(browser.name) and paste it into the address bar."))
    }

    func showFolder() {
        do {
            let folder = try app.support.prepareExtension()
            let path = folder.path(percentEncoded: false)
            app.system.copy(path.count > 1 && path.hasSuffix("/") ? String(path.dropLast()) : path)
            app.desktop?.didWritePasteboard()
            app.system.reveal([folder])
            note(.folder, String(localized: "Path copied. In the browser’s dialog, press ⇧⌘G and paste it, or drag the folder in from the Finder."))
        } catch {
            note(.folder, String(localized: "The extension folder could not be prepared. Reinstall MacDM."))
        }
    }

    func copyToken() async {
        await capture.copyToken()
        note(.token, capture.copyMessage)
    }

    func openSafariSettings() async {
        note(.safari, await app.system.openSafariExtensionSettings()
            ? nil : String(localized: "Safari could not open its settings. Choose Safari > Settings, then Extensions."))
    }

    func turnOnCapture() async {
        await capture.setEnabled(true)
    }
}

extension ChromiumBrowser {
    var isMistakenForChrome: Bool { self != .chrome && reportedName == ChromiumBrowser.chrome.reportedName }
}
