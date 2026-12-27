import Foundation
import MacDMModels
import MacDMStore
import os

let mediaLog = Logger(subsystem: "local.macdm.app", category: "media")

/// Everything the merge needs besides the pieces, so that a job whose pieces are complete can be
/// merged after a relaunch without asking the server again. Saved as `merge.json`.
struct MergeRecipe: Codable, Sendable, Equatable {
    struct Track: Codable, Sendable, Equatable {
        var id: String
        var kind: MediaTrackKind
        /// ffmpeg's input, relative to the working directory.
        var input: String
        var isPlaylist: Bool
        var codecs: [String]
        var language: String?
        var carriesAudio: Bool
        /// As in `TrackPlan`; nil when the track is one part.
        var parts: [MediaPart]?

        /// ffmpeg's input for one part.
        func input(part: Int) -> String {
            let name = input as NSString
            return "\(name.deletingPathExtension).\(part).\(name.pathExtension)"
        }
    }

    var tracks: [Track]
    var container: MediaContainer
    /// Seconds.
    var duration: Double
    /// Being written by ffmpeg. Whatever is there after a crash is incomplete.
    var output: String?

    /// More than one: each part is merged by itself, then all are joined.
    var partCount: Int { tracks.compactMap { $0.kind == .subtitle ? nil : $0.parts?.count }.max() ?? 1 }

    /// The picture and sound of one part.
    func part(_ index: Int) -> MergeRecipe {
        var result = self
        result.tracks.removeAll { $0.kind == .subtitle }
        for track in result.tracks.indices { result.tracks[track].input = result.tracks[track].input(part: index) }
        return result
    }
}

/// Written next to the working directory once the merged file is complete, because the directory is
/// then deleted: if the app stops before post-processing, the file is not made again.
struct MergedFile: Codable, Sendable, Equatable {
    var path: String
    var bytes: Int64
    var averageBytesPerSecond: Double
}

/// `media/<jobID>/` (spec/08 section 3.4). Every path is built from checked names.
struct WorkingDirectory: Sendable {
    static let maximumStateBytes = 64 << 20

    let url: URL
    private let marker: URL

    init(paths: AppPaths, job: Job.ID) {
        url = paths.mediaDirectory(job)
        marker = Self.marker(paths, job)
    }

    var path: String { url.path(percentEncoded: false) }

    private static func marker(_ paths: AppPaths, _ job: Job.ID) -> URL {
        paths.mediaDirectory.appending(path: "\(job.uuidString).merged.json", directoryHint: .notDirectory)
    }

    func file(_ name: String) -> URL { url.appending(path: name, directoryHint: .notDirectory) }

    func create(_ folder: String? = nil) throws {
        let folder = folder.map { url.appending(path: $0, directoryHint: .isDirectory) } ?? url
        // Keys are stored here.
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
    }

    func remove(_ name: String) { try? FileManager.default.removeItem(at: url.appending(path: name)) }
    func removeAll() { try? FileManager.default.removeItem(at: url) }

    // MARK: State

    /// nil when there is none. Progress that cannot be used is an error, never silently dropped.
    func loadState(for job: Job.ID) throws(EngineError) -> MediaResumeState? {
        guard let data = try read("state.json") else { return nil }
        guard let state = try? MacDMJSON.decoder().decode(MediaResumeState.self, from: data) else {
            throw .resumeDataInvalid("the saved progress cannot be read")
        }
        try Self.check(state, job: job)
        return state
    }

    static func check(_ state: MediaResumeState, job: Job.ID) throws(EngineError) {
        guard state.version == MediaResumeState.currentVersion else { throw .resumeDataInvalid("unknown version \(state.version)") }
        guard state.jobID == job else { throw .resumeDataInvalid("it belongs to another download") }
        // These become paths.
        let isSafe = state.tracks.allSatisfy { track in
            MediaID.isValid(track.id) && track.pieces.allSatisfy { isSafeName($0.file) && $0.size ?? 0 >= 0 }
        }
        guard isSafe else { throw .resumeDataInvalid("it names files outside its folder") }
    }

    static func isSafeName(_ name: String) -> Bool {
        !name.isEmpty && name.utf8.count <= 64 && !name.hasPrefix(".") && name.utf8.allSatisfy {
            (48...57).contains($0) || (97...122).contains($0) || $0 == UInt8(ascii: ".") || $0 == UInt8(ascii: "-")
        }
    }

    func save(_ state: MediaResumeState) throws { try AtomicFile.write(MacDMJSON.encoder().encode(state), to: file("state.json")) }

    func loadRecipe() -> MergeRecipe? {
        guard let data = try? read("merge.json") else { return nil }
        return try? MacDMJSON.decoder().decode(MergeRecipe.self, from: data)
    }

    func save(_ recipe: MergeRecipe) throws { try AtomicFile.write(MacDMJSON.encoder().encode(recipe), to: file("merge.json")) }

    private func read(_ name: String) throws(EngineError) -> Data? {
        let path = file(name).path(percentEncoded: false)
        guard let handle = FileHandle(forReadingAtPath: path) else {
            if errno == ENOENT || !FileManager.default.fileExists(atPath: path) { return nil }
            throw .resumeDataInvalid("the saved progress cannot be opened")
        }
        defer { try? handle.close() }
        guard let data = try? handle.read(upToCount: Self.maximumStateBytes + 1) ?? Data(), data.count <= Self.maximumStateBytes else {
            throw .resumeDataInvalid("the saved progress is too long")
        }
        return data
    }

    /// Size of a regular file; nil for anything else.
    static func size(_ path: String) -> Int64? {
        var info = stat()
        guard lstat(path, &info) == 0, info.st_mode & S_IFMT == S_IFREG else { return nil }
        return Int64(info.st_size)
    }

    // MARK: The merged file

    static let partMark = ".macdmpart."

    /// Deletes a file that a merge was writing, and nothing else.
    static func deleteOutput(_ path: String?) {
        guard let path, path.hasPrefix("/"), (path as NSString).lastPathComponent.contains(partMark), size(path) != nil else { return }
        unlink(path)
    }

    func saveMerged(_ merged: MergedFile) throws { try AtomicFile.write(MacDMJSON.encoder().encode(merged), to: marker) }
    func forgetMerged() { try? FileManager.default.removeItem(at: marker) }

    /// nil when there is none or its file is not there any more.
    func loadMerged() -> MergedFile? { Self.merged(at: marker) }

    private static func merged(at url: URL) -> MergedFile? {
        guard let data = try? Data(contentsOf: url), let merged = try? MacDMJSON.decoder().decode(MergedFile.self, from: data),
              merged.path.hasPrefix("/"), (merged.path as NSString).lastPathComponent.contains(partMark),
              size(merged.path) == merged.bytes else { return nil }
        return merged
    }

    /// Post-processing renames the merged file, which makes its marker useless.
    static func removeStaleMarkers(_ paths: AppPaths) {
        let files = (try? FileManager.default.contentsOfDirectory(at: paths.mediaDirectory, includingPropertiesForKeys: nil)) ?? []
        for file in files where file.lastPathComponent.hasSuffix(".merged.json") && merged(at: file) == nil {
            try? FileManager.default.removeItem(at: file)
        }
    }
}
