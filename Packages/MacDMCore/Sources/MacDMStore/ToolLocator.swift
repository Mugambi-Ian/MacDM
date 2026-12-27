import Foundation
import MacDMModels

/// Finds ffmpeg, 7zz, and the other external tools (spec/08 section 5, spec/09 section 5.3).
/// Lives here because both the media and post-processing modules need it.
///
/// Nothing is remembered between calls except the login shell's `PATH`, so a tool installed while
/// the app runs is found by the next call.
public actor ToolLocator: ToolLocating {
    /// Runs a program with no shell and returns what it printed, or nil when it could not be
    /// started, exited with an error, or ran past `timeout`.
    typealias Runner = @Sendable (_ executable: String, _ arguments: [String], _ timeout: Duration) async -> String?

    static let timeout: Duration = .seconds(2)

    private let run: Runner
    private let isExecutable: @Sendable (String) -> Bool
    private let bundled: [ExternalTool: String]
    private var loginDirectories: [String]?

    public init() {
        self.init(run: ToolLocator.runProcess, bundled: ToolLocator.bundledTools()) {
            FileManager.default.isExecutableFile(atPath: $0)
        }
    }

    init(run: @escaping Runner, bundled: [ExternalTool: String] = [:], isExecutable: @escaping @Sendable (String) -> Bool) {
        self.run = run
        self.bundled = bundled
        self.isExecutable = isExecutable
    }

    /// The tools the app carries next to its own executable. The app's 7-Zip can unpack RAR;
    /// Homebrew's is built without those decoders.
    static func bundledTools(in bundle: Bundle = .main) -> [ExternalTool: String] {
        guard let path = bundle.url(forAuxiliaryExecutable: ExternalTool.sevenZip.rawValue)?.path(percentEncoded: false)
        else { return [:] }
        return [.sevenZip: path]
    }

    public func locate(_ tool: ExternalTool, preferredPath: String?) async -> ToolLocation? {
        var tried = Set<String>()
        var fixed: [String] = []
        if let preferredPath, !preferredPath.isEmpty { fixed.append(preferredPath) }
        // The owner's own choice first, then the one the app carries, then what is installed.
        if let path = bundled[tool] { fixed.append(path) }
        fixed += Self.fixedDirectories(for: tool).map { $0 + "/" + tool.rawValue }
        for path in fixed where tried.insert(path).inserted {
            if let found = await validate(tool, at: path) { return found }
        }
        // The login shell is asked only when the usual places have nothing.
        for directory in await loginPath() {
            let path = directory + "/" + tool.rawValue
            guard tried.insert(path).inserted else { continue }
            if let found = await validate(tool, at: path) { return found }
        }
        return nil
    }

    // MARK: Steps

    static func fixedDirectories(for tool: ExternalTool) -> [String] {
        switch tool {
        case .bsdtar, .ditto: ["/usr/bin"]
        case .ffmpeg, .ffprobe, .sevenZip, .unar: ["/opt/homebrew/bin", "/usr/local/bin"]
        }
    }

    /// The arguments that make the tool print its version and exit 0. nil: it has none, so being
    /// an executable file is all that is checked.
    static func versionArguments(for tool: ExternalTool) -> [String]? {
        switch tool {
        case .ffmpeg, .ffprobe: ["-version"]
        case .sevenZip: []
        case .unar: ["-v"]
        case .bsdtar: ["--version"]
        case .ditto: nil
        }
    }

    private func validate(_ tool: ExternalTool, at path: String) async -> ToolLocation? {
        guard path.hasPrefix("/"), !path.utf8.contains(0), isExecutable(path) else { return nil }
        guard let arguments = Self.versionArguments(for: tool) else { return ToolLocation(path: path) }
        guard let output = await run(path, arguments, Self.timeout) else { return nil }
        return ToolLocation(path: path, version: Self.versionLine(output))
    }

    /// The first line that says anything, shortened for display.
    static func versionLine(_ output: String) -> String? {
        let line = output.split(whereSeparator: \.isNewline)
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .first { !$0.isEmpty }
        guard let line else { return nil }
        return String(line.prefix(200))
    }

    private func loginPath() async -> [String] {
        if let loginDirectories { return loginDirectories }
        let output = await run("/bin/zsh", ["-lc", "echo $PATH"], Self.timeout) ?? ""
        let directories = Self.directories(inLoginOutput: output)
        loginDirectories = directories
        return directories
    }

    /// A profile may print lines of its own before the answer, so the last line is the `PATH`.
    /// Entries that are not absolute are dropped: a tool is never run from the current directory.
    static func directories(inLoginOutput output: String) -> [String] {
        let last = output.split(whereSeparator: \.isNewline).last.map(String.init) ?? ""
        var seen = Set<String>()
        return last.split(separator: ":").map(String.init).filter { $0.hasPrefix("/") && seen.insert($0).inserted }
    }

    // MARK: Running

    private struct Unchecked<Value>: @unchecked Sendable { let value: Value }

    /// Output goes to a temporary file, not a pipe, so nothing here can block on a child that
    /// keeps the pipe open or prints more than a pipe holds.
    static let runProcess: Runner = { executable, arguments, timeout in
        let directory = FileManager.default.temporaryDirectory
        let file = directory.appendingPathComponent("macdm-tool-\(UUID().uuidString).out")
        guard FileManager.default.createFile(atPath: file.path, contents: nil, attributes: [.posixPermissions: 0o600]),
              let handle = try? FileHandle(forWritingTo: file)
        else { return nil }
        defer {
            try? handle.close()
            try? FileManager.default.removeItem(at: file)
        }

        let process = Process()
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = arguments
        process.environment = ["PATH": "/usr/bin:/bin:/usr/sbin:/sbin", "HOME": NSHomeDirectory()]
        process.currentDirectoryURL = directory
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = handle
        process.standardError = FileHandle.nullDevice
        let box = Unchecked(value: process)

        let succeeded: Bool = await withCheckedContinuation { continuation in
            box.value.terminationHandler = { finished in
                continuation.resume(returning: finished.terminationReason == .exit && finished.terminationStatus == 0)
            }
            do {
                try box.value.run()
            } catch {
                box.value.terminationHandler = nil
                continuation.resume(returning: false)
                return
            }
            let seconds = Double(timeout.components.seconds) + Double(timeout.components.attoseconds) / 1e18
            DispatchQueue.global().asyncAfter(deadline: .now() + seconds) {
                guard box.value.isRunning else { return }
                box.value.terminate()
                DispatchQueue.global().asyncAfter(deadline: .now() + 0.5) {
                    if box.value.isRunning { kill(box.value.processIdentifier, SIGKILL) }
                }
            }
        }
        guard succeeded, let reader = try? FileHandle(forReadingFrom: file) else { return nil }
        defer { try? reader.close() }
        let data = (try? reader.read(upToCount: 64 * 1024)) ?? Data()
        return String(decoding: data, as: UTF8.self)
    }
}
