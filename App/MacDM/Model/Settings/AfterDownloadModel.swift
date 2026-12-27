import Foundation
import MacDMModels
import MacDMPost
import MacDMStore
import Observation

/// What the After Download tab does beyond plain toggles. A command is switched on, or tried, only
/// after the owner has been shown its full text; changing the text switches it off again.
@Observable @MainActor
final class AfterDownloadModel {
    enum CommandQuestion: Identifiable, Equatable {
        case enable(String)
        case test(String)

        var id: String { text }
        var text: String {
            switch self {
            case .enable(let text), .test(let text): text
            }
        }
    }

    static let installCommand = "brew install sevenzip"

    var question: CommandQuestion?
    private(set) var commandOutput: String?
    private(set) var webhookResult: String?
    private(set) var isTesting = false
    /// nil until looked for.
    private(set) var extractor: String?
    private(set) var needsSevenZip = false

    @ObservationIgnored private let app: AppModel
    @ObservationIgnored private let tools: any ToolLocating
    @ObservationIgnored let actions: PostActions

    init(app: AppModel, tools: any ToolLocating = ToolLocator(), actions: PostActions? = nil) {
        self.app = app
        self.tools = tools
        self.actions = actions ?? PostActions(
            settings: { [weak app] in await app?.settings ?? Settings() }, secrets: app.support.secrets)
    }

    // MARK: Command

    func setCommandText(_ text: String) {
        guard text != app.settings.postCommand.text else { return }
        commandOutput = nil
        app.updateSettings {
            $0.postCommand.text = text
            $0.postCommand.enabled = false
        }
    }

    /// Switching on asks first; switching off does not.
    func setCommandEnabled(_ on: Bool) {
        let text = app.settings.postCommand.text
        if !on {
            app.updateSettings { $0.postCommand.enabled = false }
        } else if !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            question = .enable(text)
        }
    }

    func requestTest() {
        let command = app.settings.postCommand
        guard !command.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
        if command.enabled {
            Task { await test(command.text) }
        } else {
            question = .test(command.text)
        }
    }

    /// The owner read the text and agreed. Nothing happens if it has changed since it was shown.
    func confirm(_ confirmed: CommandQuestion) async {
        question = nil
        guard confirmed.text == app.settings.postCommand.text else { return }
        switch confirmed {
        case .enable(let text):
            app.updateSettings { settings in
                if settings.postCommand.text == text { settings.postCommand.enabled = true }
            }
        case .test(let text):
            await test(text)
        }
    }

    private func test(_ text: String) async {
        guard !isTesting else { return }
        isTesting = true
        commandOutput = nil
        defer { isTesting = false }
        do {
            let output = try await actions.testCommand(PostCommand(text: text))
            commandOutput = output.isEmpty ? String(localized: "The command finished without printing anything.") : output
        } catch {
            commandOutput = String(localized: "The command could not be run.")
        }
    }

    // MARK: Webhook

    var webhookURL: String { (try? app.support.secrets.get(.webhookURL)) ?? "" }

    /// Empty removes it. Returns what to tell the owner when nothing was saved.
    func setWebhookURL(_ text: String) -> String? {
        let text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if !text.isEmpty, WebhookAddress.url(text) == nil {
            return String(localized: "Use an https address. Plain http is only for this Mac and private network addresses.")
        }
        do {
            try app.support.secrets.set(text.isEmpty ? nil : text, for: .webhookURL)
        } catch {
            return String(localized: "The address could not be saved. Try again.")
        }
        webhookResult = nil
        app.updateSettings {
            $0.webhook.hasURL = !text.isEmpty
            if text.isEmpty { $0.webhook.enabled = false }
        }
        return nil
    }

    func testWebhook() async {
        guard !isTesting else { return }
        isTesting = true
        webhookResult = nil
        defer { isTesting = false }
        do {
            try await actions.testWebhook()
            webhookResult = String(localized: "The webhook accepted the test message.")
        } catch {
            let error = error as? JobError
            webhookResult = [error?.message, error?.detail].compactMap(\.self).joined(separator: " ")
        }
    }

    // MARK: Extractor

    func lookForExtractor() async {
        if let found = await tools.locate(.sevenZip, preferredPath: nil) {
            extractor = String(localized: "7-Zip at \(found.path)")
            needsSevenZip = false
        } else if let found = await tools.locate(.unar, preferredPath: nil) {
            extractor = String(localized: "unar at \(found.path)")
            needsSevenZip = false
        } else {
            extractor = String(localized: "7-Zip not installed")
            needsSevenZip = true
        }
    }

    func copyInstallCommand() {
        app.system.copy(Self.installCommand)
        app.desktop?.didWritePasteboard()
    }
}
