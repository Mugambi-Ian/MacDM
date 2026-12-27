import Foundation
import MacDMModels
import os

/// Combines complete tracks with ffmpeg, without re-encoding (spec/08 sections 3.5 and 5).
struct Merger: Sendable {
    var ffmpeg: String
    /// The working directory.
    var directory: URL

    struct Failure: Error, Equatable {
        /// The container cannot hold one of the codecs.
        var isIncompatible: Bool
        /// Last lines of what ffmpeg said.
        var detail: String
    }

    /// `progress` gets the time written so far, in seconds. Returns the length of the
    /// result; nil when that is not known.
    @discardableResult
    func merge(_ recipe: MergeRecipe, container: MediaContainer, to output: String, progress: @escaping @Sendable (Double) -> Void) async throws -> Double? {
        for track in recipe.tracks where track.isPlaylist {
            if let problem = LocalPlaylist.problem(track.input, in: directory) { throw Failure(isIncompatible: false, detail: problem) }
        }
        guard recipe.partCount > 1 else {
            let seconds = try await run(Self.arguments(recipe, container: container, output: output), progress)
            // ffmpeg reports the track that is furthest behind, and the last subtitle may be long past.
            return recipe.tracks.contains { $0.kind == .subtitle } ? nil : seconds
        }
        do {
            return try await join(recipe, through: .mp4, container: container, to: output, progress: progress)
        } catch let failure as Failure where failure.isIncompatible && container == .mkv {
            return try await join(recipe, through: .mkv, container: container, to: output, progress: progress)
        }
    }

    /// The clocks of two parts have nothing to do with each other, and picture and sound rarely end
    /// together. So each part is put together first, and the parts are joined as wholes. `format` is
    /// theirs: MP4 keeps the order in which frames are decoded, which Matroska does not store.
    private func join(_ recipe: MergeRecipe, through format: MediaContainer, container: MediaContainer, to output: String,
                      progress: @escaping @Sendable (Double) -> Void) async throws -> Double {
        let parts = (0..<recipe.partCount).map { "part-\($0).\(format.rawValue)" }
        defer { for part in parts { try? FileManager.default.removeItem(at: directory.appending(path: part)) } }
        var done = 0.0
        for (index, part) in parts.enumerated() {
            let before = done
            done += try await run(Self.arguments(recipe.part(index), container: format, output: part)) { progress((before + $0) / 2) }
        }
        let list = "ffconcat version 1.0\n" + parts.map { "file \($0)\n" }.joined()
        try Data(list.utf8).write(to: directory.appending(path: Self.partList), options: .atomic)
        let half = done
        let joined = try await run(Self.arguments(recipe, container: container, output: output, isJoining: true)) { progress((half + $0) / 2) }
        return recipe.tracks.contains { $0.kind == .subtitle } ? done : min(done, joined)
    }

    /// Names the files made from the parts, and nothing else.
    static let partList = "parts.txt"

    private func run(_ arguments: [String], _ progress: @escaping @Sendable (Double) -> Void) async throws -> Double {
        let written = OSAllocatedUnfairLock(initialState: 0.0)
        let result = try await ToolProcess.run(ffmpeg, arguments, in: directory) { line in
            guard line.hasPrefix("out_time_us="), let time = Double(line.dropFirst(12)) else { return }
            written.withLock { $0 = max($0, time / 1_000_000) }
            progress(max(0, time / 1_000_000))
        }
        try Task.checkCancellation()
        // ffmpeg leaves out pieces it may not open and still reports success.
        let isBlocked = result.errors.contains { $0.contains("not on whitelist") || $0.contains("Failed to open segment") }
        guard result.status == 0, !isBlocked else {
            // The header is written first, so this is about the codecs and not about the data.
            let isIncompatible = result.errors.contains { $0.contains("Could not write header") || $0.contains("not currently supported in container") }
            throw Failure(isIncompatible: isIncompatible && !isBlocked, detail: result.errors.joined(separator: "\n"))
        }
        return written.withLock { $0 }
    }

    /// `hls` is for the playlist written here. ffmpeg does not take a piece for one, because no piece
    /// is called `.m3u8`.
    static let formats = "hls,mpegts,mov,matroska,aac,loas,mp3,ac3,eac3,flac,truehd,dts,webvtt"

    /// An array, never a command line: names cannot become options or commands.
    /// `isJoining`: picture and sound come from the finished parts.
    static func arguments(_ recipe: MergeRecipe, container: MediaContainer, output: String, isJoining: Bool = false) -> [String] {
        var arguments = ["-hide_banner", "-nostdin", "-nostats", "-loglevel", "warning", "-y"]
        if isJoining {
            // The list may be a list only here, where no downloaded file is read.
            arguments += ["-protocol_whitelist", "file", "-format_whitelist", "concat,mov,matroska", "-f", "concat", "-i", partList]
        }
        let inputs = recipe.tracks.filter { !isJoining || $0.kind == .subtitle }
        for track in inputs {
            // No network, whatever a playlist or a piece says.
            // And no format that names other files: a "piece" may be a list in disguise.
            arguments += ["-protocol_whitelist", "file,crypto", "-format_whitelist", formats]
            if track.isPlaylist { arguments += ["-allowed_extensions", "ALL", "-f", "hls"] }
            arguments += ["-i", track.input]
        }
        var audio = 0
        var subtitles = 0
        if isJoining { arguments += ["-map", "0:v?", "-map", "0:a?"] }
        var index = isJoining ? 0 : -1
        for track in recipe.tracks {
            let isInput = !isJoining || track.kind == .subtitle
            if isInput { index += 1 }
            switch track.kind {
            case .video:
                // A stream given without a list of variants may turn out to have sound only.
                if !isInput { break }
                arguments += track.carriesAudio ? ["-map", "\(index):v:0?", "-map", "\(index):a?"] : ["-map", "\(index):v:0"]
            case .audio:
                if isInput { arguments += ["-map", "\(index):a:0"] }
                // After the sound in the video track, if any, the numbers are not known; then there is
                // at most the stream's own.
                if !recipe.tracks.contains(where: \.carriesAudio), let language = language(track) { arguments += ["-metadata:s:a:\(audio)", "language=\(language)"] }
                audio += 1
            case .subtitle:
                arguments += ["-map", "\(index):s:0"]
                if let language = language(track) { arguments += ["-metadata:s:s:\(subtitles)", "language=\(language)"] }
                subtitles += 1
            }
        }
        arguments += ["-c", "copy"]
        switch container {
        case .mp4:
            if subtitles > 0 { arguments += ["-c:s", "mov_text"] }
            // ffmpeg adds the filter by itself where it is needed; asking for it fails on other codecs.
            let sound = recipe.tracks.flatMap(\.codecs).filter { codec in ["mp4a", "ac-3", "ec-3", "opus", "flac", "mp3"].contains { codec.lowercased().hasPrefix($0) } }
            if !sound.isEmpty, sound.allSatisfy({ ["mp4a.40.2", "mp4a.40.5", "mp4a.40.29"].contains($0.lowercased()) }),
               recipe.tracks.contains(where: \.isPlaylist) { arguments += ["-bsf:a", "aac_adtstoasc"] }
            arguments += ["-movflags", "+faststart", "-f", "mp4"]
        case .mkv:
            arguments += ["-f", "matroska"]
        }
        return arguments + ["-progress", "pipe:1", output]
    }

    /// Three letters, which is all MP4 can store.
    private static func language(_ track: MergeRecipe.Track) -> String? {
        track.language.flatMap { Locale.Language(identifier: $0).languageCode?.identifier(.alpha3) }
            .flatMap { $0.count == 3 && $0.utf8.allSatisfy { (97...122).contains($0) } ? $0 : nil }
    }
}

/// The playlists given to ffmpeg are written by this module, but they are checked again before use.
enum LocalPlaylist {
    /// nil when every name in it is a file inside `directory`.
    static func problem(_ name: String, in directory: URL) -> String? {
        guard let text = try? String(contentsOf: directory.appending(path: name), encoding: .utf8) else { return "\(name) cannot be read" }
        for line in text.split(separator: "\n") {
            var names: [Substring] = []
            if line.hasPrefix("#") {
                var rest = line
                while let start = rest.range(of: "URI=\"") {
                    rest = rest[start.upperBound...]
                    let end = rest.firstIndex(of: "\"") ?? rest.endIndex
                    names.append(rest[..<end])
                    rest = rest[end...]
                }
            } else {
                names = [line]
            }
            for file in names {
                let parts = file.split(separator: "/", omittingEmptySubsequences: false).map(String.init)
                guard parts.count == 2, WorkingDirectory.isSafeName(parts[1]),
                      parts[0].utf8.allSatisfy({ (97...122).contains($0) || (48...57).contains($0) || $0 == 45 || $0 == 95 }), !parts[0].isEmpty else {
                    return "\(name) names something that is not one of its pieces"
                }
                guard WorkingDirectory.size(directory.appending(path: String(file)).path(percentEncoded: false)) != nil else { return "\(file) is missing" }
            }
        }
        return nil
    }
}

/// Runs a tool with no shell, no input, and almost no environment. Cancelling the task ends it.
enum ToolProcess {
    struct Result: Sendable {
        var status: Int32
        /// The last 20 lines of standard error.
        var errors: [String]
    }

    static let keptLines = 20
    /// How long a tool gets to end by itself after being asked.
    static let grace = 2.0

    private struct Unchecked<Value>: @unchecked Sendable { let value: Value }

    private struct State: Sendable {
        var isCancelled = false
        var remaining = 3
        var output = LineSplitter()
        var errors = LineSplitter()
        var lines: [String] = []
        var status: Int32 = -1
        var continuation: CheckedContinuation<Result, Never>?
    }

    static func run(_ path: String, _ arguments: [String], in directory: URL, onLine: @escaping @Sendable (String) -> Void) async throws -> Result {
        let process = Process()
        process.executableURL = URL(filePath: path)
        process.arguments = arguments
        process.currentDirectoryURL = directory
        let environment = ProcessInfo.processInfo.environment
        process.environment = ["PATH": environment["PATH"] ?? "/usr/bin:/bin", "HOME": environment["HOME"] ?? NSHomeDirectory()]
        process.standardInput = FileHandle.nullDevice
        let output = Pipe()
        let errors = Pipe()
        process.standardOutput = output
        process.standardError = errors

        let state = OSAllocatedUnfairLock(initialState: State())
        // `Process` may be told to terminate from any thread.
        let box = Unchecked(value: process)

        /// Called when the process has ended and when each pipe is empty.
        @Sendable func partDone() {
            let (continuation, result) = state.withLock { state -> (CheckedContinuation<Result, Never>?, Result) in
                state.remaining -= 1
                guard state.remaining == 0 else { return (nil, Result(status: 0, errors: [])) }
                defer { state.continuation = nil }
                return (state.continuation, Result(status: state.status, errors: state.lines))
            }
            continuation?.resume(returning: result)
        }

        output.fileHandleForReading.readabilityHandler = { handle in
            let data = handle.availableData
            for line in state.withLock({ $0.output.add(data) }) { onLine(line) }
            if data.isEmpty {
                handle.readabilityHandler = nil
                partDone()
            }
        }
        errors.fileHandleForReading.readabilityHandler = { handle in
            let data = handle.availableData
            state.withLock { state in
                state.lines = Array((state.lines + state.errors.add(data)).suffix(keptLines))
            }
            if data.isEmpty {
                handle.readabilityHandler = nil
                partDone()
            }
        }
        process.terminationHandler = { process in
            state.withLock { state in
                state.status = process.terminationReason == .exit ? process.terminationStatus : -process.terminationStatus
            }
            partDone()
        }

        return try await withTaskCancellationHandler {
            try Task.checkCancellation()
            do { try process.run() } catch {
                output.fileHandleForReading.readabilityHandler = nil
                errors.fileHandleForReading.readabilityHandler = nil
                process.terminationHandler = nil
                throw error
            }
            let result = await withCheckedContinuation { continuation in
                let (isOver, isCancelled) = state.withLock { state in
                    if state.remaining > 0 { state.continuation = continuation }
                    return (state.remaining == 0, state.isCancelled)
                }
                if isOver { continuation.resume(returning: state.withLock { Result(status: $0.status, errors: $0.lines) }) }
                if isCancelled { end(box.value) }
            }
            return result
        } onCancel: {
            state.withLock { $0.isCancelled = true }
            end(box.value)
        }
    }

    private static func end(_ process: Process) {
        guard process.isRunning else { return }
        process.terminate()
        let box = Unchecked(value: process)
        DispatchQueue.global().asyncAfter(deadline: .now() + grace) {
            if box.value.isRunning { kill(box.value.processIdentifier, SIGKILL) }
        }
    }
}

/// Bytes to lines, with a bound on what an endless line can use.
struct LineSplitter: Sendable {
    static let maximumLength = 4096
    private var rest = Data()

    /// An empty `data` is the end: it gives back what is left.
    mutating func add(_ data: Data) -> [String] {
        var lines: [String] = []
        func take(_ line: some DataProtocol) {
            if !line.isEmpty { lines.append(String(decoding: line.prefix(Self.maximumLength), as: UTF8.self)) }
        }
        rest.append(data)
        while let end = rest.firstIndex(where: { $0 == 10 || $0 == 13 }) {
            take(rest[..<end])
            rest = Data(rest[rest.index(after: end)...])
        }
        if data.isEmpty || rest.count > Self.maximumLength {
            take(rest)
            rest = Data()
        }
        return lines
    }
}
