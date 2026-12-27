import Foundation
import MacDMModels
import Observation

/// The "Create Torrent…" sheet.
@Observable @MainActor
final class CreateTorrentForm: Identifiable {
    enum State: Equatable {
        case editing
        /// 0...1.
        case creating(Double)
        case done(URL, seeds: Bool)
    }

    var source: URL?
    var version = TorrentMetaVersion.hybrid
    /// nil: automatic.
    var pieceLength: Int64?
    var trackers = ""
    var webSeeds = ""
    var isPrivate = false
    var comment = ""
    var sourceTag = ""
    var includesHiddenFiles = false
    var startSeeding = true
    private(set) var summary: TorrentRecipeSummary?
    private(set) var isSummarizing = false
    private(set) var state = State.editing
    private(set) var problem: String?

    @ObservationIgnored private let queue: any QueueFacade
    @ObservationIgnored private var work: Task<Void, Never>?

    init(queue: any QueueFacade) { self.queue = queue }

    /// What the summary depends on.
    struct Subject: Equatable {
        var source: URL?
        var version: TorrentMetaVersion
        var pieceLength: Int64?
        var includesHiddenFiles: Bool
    }
    var subject: Subject { Subject(source: source, version: version, pieceLength: pieceLength, includesHiddenFiles: includesHiddenFiles) }

    var recipe: TorrentRecipe? {
        source.map {
            TorrentRecipe(source: $0, version: version, pieceLength: pieceLength, trackers: TorrentRecipe.trackers(trackers),
                          webSeeds: webSeeds.split(whereSeparator: \.isNewline).map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty },
                          isPrivate: isPrivate, comment: comment.trimmingCharacters(in: .whitespacesAndNewlines),
                          sourceTag: sourceTag.trimmingCharacters(in: .whitespacesAndNewlines), includesHiddenFiles: includesHiddenFiles)
        }
    }

    var isCreating: Bool { if case .creating = state { true } else { false } }
    var canCreate: Bool { summary != nil && !isSummarizing && !isCreating }
    /// For the save panel.
    var fileName: String { (summary?.name ?? source?.lastPathComponent ?? "") + ".torrent" }

    /// Dropped files. One torrent has one source.
    func take(_ urls: [URL]) -> Bool {
        guard state == .editing, urls.count == 1, let url = urls.first, url.isFileURL else { return false }
        source = url
        return true
    }

    /// Counts the files. Called again whenever `subject` changes.
    func summarize() async {
        summary = nil
        problem = nil
        guard let recipe else { return }
        isSummarizing = true
        defer { if !Task.isCancelled { isSummarizing = false } }
        do {
            let found = try await queue.summarizeTorrent(recipe)
            if !Task.isCancelled { summary = found }
        } catch {
            if !Task.isCancelled { problem = Self.message(error) }
        }
    }

    func create(_ output: URL) {
        guard canCreate, let recipe else { return }
        state = .creating(0)
        problem = nil
        let seeds = startSeeding
        let (steps, continuation) = AsyncStream<Double>.makeStream(bufferingPolicy: .bufferingNewest(1))
        let follow = Task { [weak self] in
            for await fraction in steps where self?.isCreating == true { self?.state = .creating(min(max(fraction, 0), 1)) }
        }
        work = Task { [queue] in
            do {
                _ = try await queue.createTorrent(recipe, output: output, startSeeding: seeds) { continuation.yield($0) }
                state = .done(output, seeds: seeds)
            } catch {
                state = .editing
                if !(error is CancellationError), !Task.isCancelled { problem = Self.message(error) }
            }
            continuation.finish()
            follow.cancel()
        }
    }

    /// Stops it. Nothing is left behind.
    func cancel() { work?.cancel() }

    func finish() async { await work?.value }

    static func note(_ version: TorrentMetaVersion) -> String {
        switch version {
        case .v1: String(localized: "Every BitTorrent app can read version 1.")
        case .v2: String(localized: "Only newer apps that know version 2 can read it. Older ones refuse the file.")
        case .hybrid: String(localized: "Every app can read it, and newer ones use version 2. The torrent file is a little larger.")
        }
    }

    static func title(_ version: TorrentMetaVersion) -> String {
        switch version {
        case .v1: String(localized: "Version 1")
        case .v2: String(localized: "Version 2")
        case .hybrid: String(localized: "Both (hybrid)")
        }
    }

    private static func message(_ error: any Error) -> String {
        (error as? TorrentCreationError)?.message ?? (error as? TorrentFilesError)?.message ?? (error as? EngineError)?.message()
            ?? error.localizedDescription
    }
}
