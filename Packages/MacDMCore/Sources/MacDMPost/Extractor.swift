import Foundation
import MacDMModels
import Synchronization

/// Why an extractor did not do what was asked.
enum ExtractorFailure: Error, Equatable {
    case wrongPassword
    /// The 1-based number of the volume, when the tool said which.
    case missingVolume(Int?)
    case damaged
    case diskFull
    /// The tool cannot take a password; 7-Zip is needed.
    case needsSevenZip
    /// Only a 7-Zip with RAR decompression can, and there is none.
    case needsRarSevenZip(RarNeed)
    /// The tool does not know how the content was compressed.
    case unsupportedMethod
    /// What came out does not match the archive's headers, or nothing more came out. Either the
    /// archive is damaged or bsdtar reads it wrongly; there is no telling which.
    case unconfirmed
    /// A volume could not be read from the disk.
    case unreadable

    enum RarNeed: Sendable, Equatable { case password, method }
}

/// One of the tools of spec/09 section 5.3 and the exact way it is called. Every call is an argument
/// array, run under `sandbox-exec` with no network and no right to write anywhere but the folder
/// being extracted into. Of the owner's home it can read only the archive, and it can start no other
/// program and, but for unar, reach no system service. That holds whatever the archive's entry names
/// say and however two tools read the same file differently.
struct Extractor: Sendable {
    enum Kind: Sendable, Equatable { case sevenZip, unar, bsdtar, ditto }

    var kind: Kind
    var path: String
    var clock: any Clock<Duration>
    /// 7-Zip only: whether it has RAR decompression.
    var unpacksRar = true
    /// 7-Zip only: when it is given up on. Its patience is longer than bsdtar's, since a test shows its
    /// progress only by the percentages and by what is read from the disk.
    var watch: ProcessRunner.Watch?
    /// Nothing in here can be read but the archive and what is extracted.
    var home = NSHomeDirectory()

    static let sandbox = "/usr/bin/sandbox-exec"
    static let listingLimit = 32 * 1024 * 1024
    static let maximumLinks = 2_000

    /// Which tool reads this archive. nil: none that is installed can.
    static func choose(
        for source: ArchiveSource, encrypted: Bool, macMetadata: Bool, tools: any ToolLocating,
        clock: any Clock<Duration>
    ) async -> Extractor? {
        func find(_ tool: ExternalTool, _ kind: Kind) async -> Extractor? {
            await tools.locate(tool, preferredPath: nil).map { Extractor(kind: kind, path: $0.path, clock: clock) }
        }
        if source.format == .rar { return await chooseForRar(tools: tools, clock: clock) }
        let isSingle = source.style == nil
        // 7-Zip would give back only the `.tar` inside a `.tar.gz`, so tar files go to bsdtar.
        if source.format == .tar { return await find(.bsdtar, .bsdtar) }
        if source.format == .zip, isSingle, macMetadata, !encrypted, let ditto = await find(.ditto, .ditto) {
            return ditto
        }
        if let found = await find(.sevenZip, .sevenZip) { return found }
        if let found = await find(.unar, .unar) { return found }
        guard isSingle, !encrypted else { return nil }
        switch source.format {
        case .zip: return await find(.ditto, .ditto)
        case .sevenZip: return await find(.bsdtar, .bsdtar)
        case .rar, .tar: return nil
        }
    }

    /// Where a 7-Zip may be besides the first one found. Homebrew's comes first and has no RAR
    /// decompression, so one the owner put elsewhere for that purpose would otherwise go unnoticed.
    static let sevenZipPlaces = ["/opt/homebrew/bin/7zz", "/usr/local/bin/7zz"]

    /// A 7-Zip that can decompress RAR, else unar, else a 7-Zip that cannot: it still lists the
    /// archive, and `RarPlan` says who unpacks it.
    static func chooseForRar(
        tools: any ToolLocating, clock: any Clock<Duration>, places: [String] = sevenZipPlaces
    ) async -> Extractor? {
        var first: Extractor?
        if let found = await tools.locate(.sevenZip, preferredPath: nil) {
            let extractor = Extractor(kind: .sevenZip, path: found.path, clock: clock)
            if await SevenZipCapability.shared.unpacksRar(extractor) { return extractor }
            for place in places where place != found.path {
                guard let other = await tools.locate(.sevenZip, preferredPath: place), other.path == place else { continue }
                let extractor = Extractor(kind: .sevenZip, path: place, clock: clock)
                if await SevenZipCapability.shared.unpacksRar(extractor) { return extractor }
            }
            first = extractor
            first?.unpacksRar = false
        }
        if let unar = await tools.locate(.unar, preferredPath: nil) {
            return Extractor(kind: .unar, path: unar.path, clock: clock)
        }
        return first
    }

    // MARK: Running

    private static let environment = [
        "PATH": "/usr/bin:/bin:/usr/sbin:/sbin", "HOME": "/var/empty",
        "LANG": "en_US.UTF-8", "LC_ALL": "en_US.UTF-8",
    ]

    /// The command line that confines `executable`. Paths are passed as parameters of the profile, never
    /// written into its text, and are resolved first, because the rules compare real paths.
    func confined(_ executable: String, _ arguments: [String], reading: [String], writable: String?) -> [String] {
        var parameters: [String] = []
        func parameter(_ path: String) -> String {
            let name = "P\(parameters.count / 2)"
            parameters += ["-D", "\(name)=\(ExtractedTree.realPath(path) ?? path)"]
            return "(param \"\(name)\")"
        }
        let programs = Self.programs(executable).map { "(literal \(parameter($0)))" }.joined()
        // Their folders too, but only the list of names: 7-Zip looks there when a name has a `*` or `?`.
        let folders = Set(reading.map { ($0 as NSString).deletingLastPathComponent }).sorted()
        let files = (reading + folders).map { "(literal \(parameter($0)))" }.joined()
        let output = writable.map { "(subpath \(parameter($0)))" } ?? ""
        var rules = """
        (version 1)(allow default)(deny network*)
        (deny file-write*)(allow file-write* (literal "/dev/null") \(output))
        (deny process-exec*)(allow process-exec-interpreter)(allow process-exec* \(programs))
        (deny file-read* (subpath \(parameter(home))))
        (allow file-read-metadata (subpath \(parameter(home))))
        (allow file-read* \(programs) \(files) \(output))
        """
        // unar is built on Foundation, and what that asks for has not been tried.
        if kind != .unar { rules += "(deny mach-lookup)" }
        return parameters + ["-p", rules, executable] + arguments
    }

    /// The files that have to be started for `executable` to run. Homebrew's 7zz is a script that does
    /// nothing but start the real one, so what a small script starts with `exec` belongs to it.
    static func programs(_ executable: String) -> [String] {
        var result: [String] = []
        var next: String? = executable
        while let path = next, result.count < 8 {
            result.append(path)
            next = nil
            guard let file = FileHandle(forReadingAtPath: path) else { break }
            defer { try? file.close() }
            guard let data = try? file.read(upToCount: 4_096), data.starts(with: Array("#!".utf8)) else { break }
            let text = String(decoding: data, as: UTF8.self)
            // `/bin/sh` is only a stand-in for the shell that this link names.
            if text.hasPrefix("#!/bin/sh"), let shell = ExtractedTree.realPath("/private/var/select/sh") { result.append(shell) }
            next = text.firstMatch(of: /(?m)^\s*exec\s+(?:"(\/[^"$`\\]+)"|(\/[^\s"'$`\\;]+))/).flatMap { ($0.1 ?? $0.2).map(String.init) }
        }
        return result
    }

    func run(
        _ executable: String, _ arguments: [String], password: String, reading: [String] = [], writable: String? = nil,
        directory: String, outputLimit: Int = 64 * 1024, dataOnly: Bool = false, timeout: Duration? = nil,
        inputFiles: [String] = [], onInput: (@Sendable (Int64) -> Void)? = nil, watch: ProcessRunner.Watch? = nil,
        onOutput: (@Sendable (Data) -> Void)? = nil
    ) async throws -> ProcessRunner.Result {
        var request = ProcessRunner.Request(
            executable: Self.sandbox, arguments: confined(executable, arguments, reading: reading, writable: writable),
            environment: Self.environment, directory: directory, input: Data((password + "\n").utf8))
        request.discardsErrors = dataOnly
        request.inputFiles = inputFiles
        request.onInput = onInput
        request.watch = watch ?? self.watch
        do {
            return try await ProcessRunner.run(request, outputLimit: outputLimit, timeout: timeout, clock: clock, onOutput: onOutput)
        } catch is ProcessRunner.LaunchError {
            throw ExtractorFailure.damaged
        }
    }

    private static func files(_ source: ArchiveSource) -> [String] {
        source.volumes.map { $0.path(percentEncoded: false) }
    }

    private static func folder(of source: ArchiveSource) -> String {
        source.first.deletingLastPathComponent().path(percentEncoded: false)
    }

    /// The meaning of a failed call, read from what the tool said.
    static func failure(_ result: ProcessRunner.Result, _ source: ArchiveSource) -> ExtractorFailure {
        let text = result.text
        let lower = text.lowercased()
        if lower.contains("wrong password") || lower.contains("cannot open encrypted archive")
            || lower.contains("requires a password") || (result.status == 255 && text.contains("Enter password")) {
            return .wrongPassword
        }
        if let match = text.firstMatch(of: /Missing volume : ([^\r\n]+)/) {
            let member = ArchiveSet.identify(fileName: String(match.1))
            return .missingVolume(member.flatMap { member in
                member.index == ArchiveSet.lastIndex ? nil : member.index - member.style.firstIndex + 1
            })
        }
        if lower.contains("unexpected end of archive"), source.style != nil { return .missingVolume(nil) }
        if lower.contains("no space left") || lower.contains("not enough space") { return .diskFull }
        if lower.contains("unsupported method") { return .unsupportedMethod }
        return .damaged
    }

    // MARK: Listing

    struct Listing: Sendable {
        /// nil when the tool cannot list; the sandbox and the check of the result still apply.
        var entries: [ArchiveEntry]?
        /// How many volumes the tool read, when it says.
        var volumes: Int?
    }

    func list(_ source: ArchiveSource, password: String) async throws -> Listing {
        let file = source.first.path(percentEncoded: false)
        let folder = Self.folder(of: source)
        switch kind {
        case .sevenZip:
            let result = try await run(path, ["l", "-slt", "-sccUTF-8", "-spd", "--", file], password: password, reading: Self.files(source),
                                       directory: folder, outputLimit: Self.listingLimit)
            guard result.status <= 1 else { throw Self.failure(result, source) }
            let text = result.text
            guard !result.truncated, var entries = ArchiveListing.parseSevenZip(text) else { throw ExtractorFailure.damaged }
            try await readLinkTargets(&entries, source, password: password)
            let volumes = text.firstMatch(of: /(?m)^Volumes = (\d+)$/).flatMap { Int($0.1) }
            return Listing(entries: entries, volumes: volumes)
        case .bsdtar, .ditto:
            let result = try await run("/usr/bin/bsdtar", ["--numeric-owner", "-tvf", file], password: "", reading: Self.files(source),
                                       directory: folder, outputLimit: Self.listingLimit)
            guard result.status == 0, !result.truncated, let entries = ArchiveListing.parseTar(result.text) else {
                throw ExtractorFailure.damaged
            }
            return Listing(entries: entries)
        case .unar:
            let lsar = (path as NSString).deletingLastPathComponent + "/lsar"
            guard FileManager.default.isExecutableFile(atPath: lsar) else { return Listing() }
            let secret = password.isEmpty ? [] : ["-password", password]
            let result = try await run(lsar, ["-j"] + secret + [file], password: "", reading: Self.files(source), directory: folder,
                                       outputLimit: Self.listingLimit, dataOnly: true)
            guard result.status == 0, !result.truncated, let entries = ArchiveListing.parseLsar(result.output) else {
                throw password.isEmpty ? ExtractorFailure.wrongPassword : .damaged
            }
            return Listing(entries: entries)
        }
    }

    /// 7-Zip does not list where a link in a zip or 7z file points: it is the entry's content.
    private func readLinkTargets(_ entries: inout [ArchiveEntry], _ source: ArchiveSource, password: String) async throws {
        var read = 0
        for index in entries.indices where entries[index].isSymbolicLink && entries[index].linkTarget == nil {
            read += 1
            guard read <= Self.maximumLinks else { throw ExtractorFailure.damaged }
            let result = try await run(
                path, ["e", "-so", "-bd", "-spd", "--", source.first.path(percentEncoded: false), entries[index].path],
                password: password, reading: Self.files(source), directory: Self.folder(of: source), outputLimit: 4_096, dataOnly: true)
            guard result.status == 0, !result.truncated, !result.output.isEmpty,
                  let target = String(data: result.output, encoding: .utf8) else {
                if result.status != 0 {
                    // RAR says which entries need a password; for the others that is not the cause.
                    throw source.format == .rar && !entries[index].isEncrypted ? ExtractorFailure.damaged : .wrongPassword
                }
                // Unreadable: left without a target, which counts as hostile.
                continue
            }
            entries[index].linkTarget = target
        }
    }

    // MARK: Testing and extracting

    /// The integrity test of spec/09 section 5.4 step 1: everything is read and checked.
    func test(_ source: ArchiveSource, password: String, progress: @escaping @Sendable (Double) -> Void) async throws {
        let file = source.first.path(percentEncoded: false)
        let folder = Self.folder(of: source)
        let result: ProcessRunner.Result
        switch kind {
        case .sevenZip:
            result = try await run(path, ["t", "-bsp1", "-sccUTF-8", "-spd", "--", file], password: password, reading: Self.files(source),
                                   directory: folder, onOutput: Self.percentages(progress))
        case .bsdtar, .ditto:
            // The content goes to the pipe and is dropped.
            result = try await run("/usr/bin/bsdtar", ["-x", "-O", "-f", file], password: "", reading: Self.files(source), directory: folder,
                                   outputLimit: 4_096, dataOnly: false)
        case .unar:
            let lsar = (path as NSString).deletingLastPathComponent + "/lsar"
            guard FileManager.default.isExecutableFile(atPath: lsar) else { return }
            let secret = password.isEmpty ? [] : ["-password", password]
            result = try await run(lsar, ["-t"] + secret + [file], password: "", reading: Self.files(source), directory: folder)
        }
        let limit: Int32 = kind == .sevenZip ? 1 : 0
        guard result.status <= limit else {
            // Content sent to the pipe must not be read as the tool's words.
            throw kind == .bsdtar || kind == .ditto ? .damaged : Self.failure(result, source)
        }
    }

    static let tarOptions = [
        "--no-same-owner", "--no-same-permissions", "--no-acls", "--no-xattrs", "--no-fflags",
    ]

    /// Extracts into `destination`, which is inside `staging`, the only folder the tool can write
    /// to. Returns false when the tool finished with warnings. It is stopped once it has written more
    /// than `limit` bytes, or, with `watchesFolder`, once `staging` holds more than that.
    func extract(
        _ source: ArchiveSource, password: String, into destination: String, staging: String, limit: Int64,
        watchesFolder: Bool = false, progress: @escaping @Sendable (Double) -> Void
    ) async throws -> Bool {
        let file = source.first.path(percentEncoded: false)
        let arguments: [String]
        switch kind {
        case .sevenZip:
            // `.` and not the path: 7-Zip replaces a `*` in `-o` with the archive's name.
            arguments = ["x", "-bsp1", "-sccUTF-8", "-y", "-aou", "-snl-", "-spd", "-o.", "--", file]
        case .unar:
            // unar takes a password only as an argument, which other processes can see.
            let secret = password.isEmpty ? [] : ["-password", password]
            arguments = ["-quiet", "-force-rename", "-no-directory", "-output-directory", destination] + secret + [file]
        case .bsdtar:
            arguments = ["-x", "-f", file, "-C", destination] + Self.tarOptions
        case .ditto:
            arguments = ["-x", "-k", file, destination]
        }
        var watch = watch ?? ProcessRunner.Watch().patient
        watch.writeLimit = min(watch.writeLimit, limit)
        if watchesFolder {
            watch.folder = staging
            watch.tick = min(watch.tick, .seconds(1))
        }
        let result = try await run(
            path, arguments, password: kind == .sevenZip ? password : "", reading: Self.files(source), writable: staging, directory: destination,
            watch: watch, onOutput: kind == .sevenZip ? Self.percentages(progress) : nil)
        if result.status == 0 { return true }
        if kind == .sevenZip, result.status == 1 { return false }
        throw Self.failure(result, source)
    }

    /// 7-Zip's `-bsp1` progress, rewritten in place with backspaces and returns. Each line is the
    /// percentage, then the number of files done, the command and the file's name, where there are any.
    ///
    /// Opening the archive has percentages of its own, with the command "Open": a large set runs
    /// through them in seconds. They are not the work. Nor is the line that follows them: 7-Zip sets
    /// the total of the work and prints before it has set how much is done, which is still what the
    /// opening left, so a bare "99%" comes before the first file. Taken for the work, the bar would
    /// stand at the end for as long as the work takes. So nothing counts until a line names a file
    /// or a number of files, and a line that falls behind the last one starts the count again.
    static func percentages(_ progress: @escaping @Sendable (Double) -> Void) -> @Sendable (Data) -> Void {
        let state = Mutex((best: -1, begun: false))
        return { data in
            let text = String(decoding: data, as: UTF8.self)
            for part in text.split(whereSeparator: { $0 == "\u{8}" || $0 == "\r" || $0 == "\n" || $0 == "\r\n" }) {
                guard let match = part.firstMatch(of: /^ *([0-9]{1,3})%(?: ([0-9]+))?(?: (.*))?$/),
                      let value = Int(match.1), value <= 100 else { continue }
                let rest = match.3.map { $0.trimmingCharacters(in: .whitespaces) } ?? ""
                let isOpening = rest == "Open" || rest.hasPrefix("Open ")
                let isBare = match.2 == nil && rest.isEmpty
                let isNew = state.withLock { state in
                    if isOpening {
                        state = (-1, false)
                        return false
                    }
                    if !state.begun {
                        guard !isBare else { return false }
                        state.begun = true
                    }
                    guard value != state.best else { return false }
                    state.best = value
                    return true
                }
                if isNew { progress(Double(value) / 100) }
            }
        }
    }
}
