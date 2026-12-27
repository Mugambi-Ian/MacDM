import Foundation
import MacDMModels

/// The command and the webhook (spec/09 sections 6.2 and 6.3), for the pipeline and for what happens
/// outside it: a download that failed, a queue that finished, and the "Test" buttons.
public struct PostActions: Sendable {
    var settings: @Sendable () async -> Settings
    var secrets: any SecretStoring
    var clock: any Clock<Duration>
    var command: PostCommandRunner

    public init(settings: @escaping @Sendable () async -> Settings, secrets: any SecretStoring,
                clock: any Clock<Duration> = ContinuousClock()) {
        self.init(settings: settings, secrets: secrets, clock: clock, command: PostCommandRunner(clock: clock))
    }

    init(settings: @escaping @Sendable () async -> Settings, secrets: any SecretStoring,
         clock: any Clock<Duration>, command: PostCommandRunner) {
        self.settings = settings
        self.secrets = secrets
        self.clock = clock
        self.command = command
    }

    // MARK: Command

    /// A command runs only when it is switched on in settings, which the owner confirms. A job can
    /// turn it off for itself but never on.
    static func wantsCommand(_ settings: Settings, _ job: Job) -> Bool {
        settings.postCommand.enabled && job.postActions?.runCommand != false
            && !settings.postCommand.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    static func wantsWebhook(_ settings: Settings, _ job: Job) -> Bool {
        settings.webhook.enabled && job.postActions?.sendWebhook != false
    }

    /// Runs the command for `job`; `file` is its file, or the folder an archive set went into.
    /// Returns a warning when it did not succeed.
    func runCommand(_ text: String, job: Job, file: String, status: String) async throws -> String? {
        let values = CommandValues(
            file: file, size: max(0, job.totalBytes ?? job.receivedBytes), url: job.primaryURL,
            category: job.category, status: status, jobID: job.id)
        do {
            return PostCommandRunner.problem(try await command.run(text, values: values))
        } catch let error as ProcessRunner.LaunchError {
            return "The command could not be started (error \(error.code))."
        }
    }

    // MARK: Webhook

    /// Returns a warning when the message was not accepted.
    func post(_ payload: WebhookPayload) async throws -> String? {
        do {
            guard let address = try secrets.get(.webhookURL) else { return "The webhook has no address." }
            try await WebhookSender(clock: clock).send(try payload.data(), to: address)
            return nil
        } catch let error as JobError {
            return [error.message, error.detail].compactMap(\.self).joined(separator: " ")
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            return "The webhook could not be sent."
        }
    }

    // MARK: Outside the pipeline

    /// For a download that has just failed: the command, when "Also run when a download fails" is
    /// ticked, and the `download.failed` webhook. Returns warnings.
    @discardableResult
    public func jobFailed(_ job: Job) async -> [String] {
        let settings = await settings()
        var warnings: [String] = []
        let file = URL(filePath: job.destinationDirectory).appending(path: FileName.sanitise(job.name))
            .path(percentEncoded: false)
        do {
            if settings.postCommand.runOnFailure, Self.wantsCommand(settings, job),
               let problem = try await runCommand(settings.postCommand.text, job: job, file: file, status: "failed") {
                warnings.append(problem)
            }
            if Self.wantsWebhook(settings, job),
               let problem = try await post(.make("download.failed", job: job, path: nil)) {
                warnings.append(problem)
            }
        } catch {
            warnings.append("Cancelled.")
        }
        return warnings
    }

    /// The `queue.finished` webhook.
    @discardableResult
    public func queueFinished() async -> String? {
        guard await settings().webhook.enabled else { return nil }
        return (try? await post(WebhookPayload(event: "queue.finished"))) ?? nil
    }

    // MARK: Tests from settings

    /// Runs the command with sample values in a folder of its own, whether or not it is enabled (the
    /// caller shows the text and asks first), and returns what it printed.
    public func testCommand(_ command: PostCommand) async throws -> String {
        let folder = FileManager.default.temporaryDirectory
            .appending(path: "macdm-command-test-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: folder) }
        let file = folder.appending(path: "Sample file.zip")
        try Data("sample".utf8).write(to: file)
        let values = CommandValues(
            file: file.path(percentEncoded: false), size: 6, url: URL(string: "https://example.com/Sample%20file.zip"),
            category: .archives, status: "completed", jobID: UUID())
        let result = try await self.command.run(command.text, values: values)
        let output = result.text.trimmingCharacters(in: .whitespacesAndNewlines)
        if let problem = PostCommandRunner.problem(result) { return problem }
        return output
    }

    /// Posts a sample `download.completed` message. Throws when it is not accepted.
    public func testWebhook() async throws {
        guard let address = try secrets.get(.webhookURL) else {
            throw JobError(code: "webhookAddress", message: "The webhook has no address.")
        }
        let job = Job(name: "Sample file.zip", sources: [Source(url: URL(string: "https://example.com/sample")!)],
                      destinationDirectory: "/tmp", totalBytes: 1_024, status: .completed)
        try await WebhookSender(clock: clock).send(
            try WebhookPayload.make("download.completed", job: job, path: "/tmp/Sample file.zip").data(), to: address)
    }
}
