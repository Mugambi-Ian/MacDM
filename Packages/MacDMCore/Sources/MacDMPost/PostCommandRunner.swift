import Foundation
import MacDMModels
import Synchronization

/// The values a command is told about (spec/09 section 6.2). They travel only as environment
/// variables: nothing from a file name or an address is ever part of the command's text, so a name
/// holding `$(…)`, quotes, or a new line is just a name. No cookie, authorization value, token, or
/// query string is among them.
struct CommandValues: Sendable, Equatable {
    var file: String
    var size: Int64
    var url: URL?
    var category: Category
    var status: String
    var jobID: Job.ID

    var environment: [String: String] {
        let file = URL(filePath: file)
        var values = [
            "MACDM_FILE": self.file,
            "MACDM_NAME": file.lastPathComponent,
            "MACDM_DIR": file.deletingLastPathComponent().path(percentEncoded: false),
            "MACDM_SIZE": String(size),
            "MACDM_URL": Self.hostAndPath(url),
            "MACDM_CATEGORY": category.rawValue,
            "MACDM_STATUS": status,
            "MACDM_JOB_ID": jobID.uuidString,
        ]
        values["MACDM_DIR"] = values["MACDM_DIR"]?.trimmingSuffix("/")
        return values.mapValues { $0.replacing("\0", with: "") }
    }

    /// Without scheme, user name, password, query, and fragment.
    static func hostAndPath(_ url: URL?) -> String {
        guard let url, url.isWebURL, let host = url.host(percentEncoded: true) else { return "" }
        return host + url.path(percentEncoded: true)
    }
}

/// Runs the owner's command, one at a time across the app.
struct PostCommandRunner: Sendable {
    static let timeout = Duration.seconds(600)
    static let outputLimit = 4 * 1024
    static let gate = SerialGate()

    var clock: any Clock<Duration>
    /// What the command inherits, before the `MACDM_` variables are added.
    var baseEnvironment: [String: String] = ProcessInfo.processInfo.environment
    var shell = "/bin/zsh"

    func run(_ text: String, values: CommandValues) async throws -> ProcessRunner.Result {
        try await Self.gate.run {
            var environment = baseEnvironment.filter { !$0.key.hasPrefix("MACDM_") }
            environment.merge(values.environment) { _, new in new }
            var directory = environment["MACDM_DIR"] ?? ""
            var isFolder: ObjCBool = false
            if !FileManager.default.fileExists(atPath: directory, isDirectory: &isFolder) || !isFolder.boolValue {
                directory = NSHomeDirectory()
            }
            return try await ProcessRunner.run(
                ProcessRunner.Request(
                    executable: shell, arguments: ["-c", text], environment: environment, directory: directory),
                outputLimit: Self.outputLimit, timeout: Self.timeout, clock: clock)
        }
    }

    /// The warning for a command that did not succeed, or nil.
    static func problem(_ result: ProcessRunner.Result) -> String? {
        guard result.status != 0 || result.timedOut else { return nil }
        let summary = result.timedOut ? "The command was stopped after 10 minutes."
            : "The command ended with status \(result.status)."
        let output = result.text.trimmingCharacters(in: .whitespacesAndNewlines)
        return output.isEmpty ? summary : summary + "\n" + output
    }
}

/// Lets one piece of work run at a time, in the order asked. Waiting can be cancelled.
final class SerialGate: Sendable {
    private struct State {
        var isBusy = false
        var waiting: [(id: UUID, continuation: CheckedContinuation<Void, any Error>)] = []
        var cancelled: Set<UUID> = []
    }

    private let state = Mutex(State())

    var waitingCount: Int { state.withLock { $0.waiting.count } }

    func run<Value: Sendable>(_ work: () async throws -> Value) async throws -> Value {
        try await enter()
        defer { leave() }
        try Task.checkCancellation()
        return try await work()
    }

    private func enter() async throws {
        let id = UUID()
        defer { state.withLock { _ = $0.cancelled.remove(id) } }
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, any Error>) in
                let result: Result<Void, any Error>? = state.withLock { state in
                    if state.cancelled.contains(id) { return .failure(CancellationError()) }
                    if !state.isBusy {
                        state.isBusy = true
                        return .success(())
                    }
                    state.waiting.append((id, continuation))
                    return nil
                }
                if let result { continuation.resume(with: result) }
            }
        } onCancel: {
            let waiter = state.withLock { state -> CheckedContinuation<Void, any Error>? in
                state.cancelled.insert(id)
                guard let index = state.waiting.firstIndex(where: { $0.id == id }) else { return nil }
                return state.waiting.remove(at: index).continuation
            }
            waiter?.resume(throwing: CancellationError())
        }
    }

    private func leave() {
        let next = state.withLock { state -> CheckedContinuation<Void, any Error>? in
            if state.waiting.isEmpty {
                state.isBusy = false
                return nil
            }
            return state.waiting.removeFirst().continuation
        }
        next?.resume()
    }
}
