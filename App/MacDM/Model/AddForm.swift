import Foundation
import MacDMModels
import Observation

/// The Add sheet's state and rules.
@Observable @MainActor
final class AddForm {
    enum Probe: Equatable {
        case idle, checking
        case result(ProbeResult)
        case failed(String)
        /// The queue would not take it.
        case refused(String)
    }

    struct Header: Identifiable, Equatable {
        let id = UUID()
        var name = ""
        var value = ""
    }

    static let probeListLimit = 20

    var linkText: String
    var asMirrors = false
    var directory: String
    var name = ""
    /// nil: automatic.
    var category: Category?
    var connections = ConnectionChoice(count: 0)
    var startImmediately = true
    var addToTop = false
    var referer = ""
    var userAgent = ""
    var headers: [Header] = []
    var cookie = ""
    var user = ""
    var password = ""
    var authorizationHeader = ""
    var sha256 = ""
    var speedLimit = ""
    var speedUnit = SpeedUnit.kilobytes
    var probe = Probe.idle
    /// A web page can open this sheet with a `macdm://` link, and a check is a request from this Mac to
    /// an address the page chose. So it waits until the owner asks, or adds the download.
    var mayCheck: Bool
    /// Drafts turned down because they are already listed.
    var duplicates: [(draft: JobDraft, existing: Job.ID, completed: Bool)] = []
    var rejection: String?
    /// The torrent that the single link stands for.
    let torrent = TorrentForm()
    /// Web links whose server said that they are torrent files.
    private var torrentLinks: Set<URL> = []

    /// What a browser handed over, by link: nothing of it goes to a link the owner types instead.
    let captured: [URL: JobDraft]
    /// The sheet was opened because the browser is downloading these again.
    let wasDownloadedBefore: Bool
    let origin: JobOrigin
    /// A folder other than the default makes the job skip category sorting.
    let defaultDirectory: String

    init(request: AddRequest, defaultDirectory: String) {
        linkText = request.urls.map(\.absoluteString).joined(separator: "\n")
        category = request.category
        name = request.name ?? ""
        referer = request.referrer?.absoluteString ?? ""
        origin = request.origin
        captured = Dictionary(request.captured.map { ($0.url, $0) }) { first, _ in first }
        wasDownloadedBefore = !request.finished.isEmpty
        duplicates = request.finished.map { ($0.draft, $0.job, true) }
        mayCheck = request.origin != .urlScheme
        directory = defaultDirectory
        self.defaultDirectory = defaultDirectory
        if request.captured.count == 1, let draft = request.captured.first {
            referer = draft.request.referer?.absoluteString ?? ""
            userAgent = draft.request.userAgent ?? ""
            if draft.explicitName { name = draft.name ?? "" }
            category = request.category ?? draft.category
        }
    }

    // MARK: Links

    static func parse(_ text: String) -> (urls: [URL], invalid: [String]) {
        var urls: [URL] = []
        var invalid: [String] = []
        for line in text.split(whereSeparator: \.isNewline) {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            guard !trimmed.isEmpty else { continue }
            if !trimmed.contains(where: \.isWhitespace), let url = URL(string: trimmed),
               LinkInput.isLink(url) || LinkInput.isTorrentFile(url) {
                urls.append(url)
            } else {
                invalid.append(trimmed)
            }
        }
        return (LinkInput.unique(urls), invalid)
    }

    var urls: [URL] { Self.parse(linkText).urls }
    var invalidLines: [String] { Self.parse(linkText).invalid }
    var mirrorMode: Bool { asMirrors && urls.count > 1 }
    var isSingle: Bool { urls.count == 1 || mirrorMode }
    /// The one link, when it is a torrent. The sheet then shows the torrent instead of the connection.
    var torrentURL: URL? {
        let urls = urls
        guard urls.count == 1, let url = urls.first,
              TorrentLink.isTorrent(url, mimeType: captured[url]?.mimeType) || captured[url]?.kind == .torrent
                || torrentLinks.contains(url) else { return nil }
        return url
    }
    /// Looking at a magnet link or a file asks nobody. A web link is fetched.
    var torrentTarget: URL? { torrentURL.flatMap { mayCheck || !$0.isWebURL ? $0 : nil } }
    /// Peers and trackers may be asked about a magnet link.
    var torrentLook: TorrentForm.Look? { torrentTarget.map { TorrentForm.Look(url: $0, mayAskPeers: mayCheck) } }
    /// The link that is checked, or would be if the owner asks.
    var checkable: URL? { isSingle && torrentURL == nil ? urls.first : nil }
    var probeTarget: URL? { mayCheck ? checkable : nil }
    /// Shows the "Check Link" button.
    var offersCheck: Bool { !mayCheck && (checkable != nil || torrentURL?.isWebURL == true) }

    /// Whether the browser's cookies or sign-in go with one of the links.
    var sendsBrowserSecrets: Bool {
        urls.contains { captured[$0].map { !$0.secrets.isEmpty } ?? false }
    }

    var isHashValid: Bool {
        let hash = sha256.trimmingCharacters(in: .whitespaces)
        return hash.isEmpty || (hash.count == 64 && hash.allSatisfy(\.isHexDigit))
    }

    var isLimitValid: Bool {
        speedLimit.trimmingCharacters(in: .whitespaces).isEmpty || speedUnit.bytesPerSecond(speedLimit) != nil
    }

    var canAdd: Bool { !urls.isEmpty && isHashValid && isLimitValid && !isRefused
        && (torrentURL == nil || torrent.canAdd) }
    private var isRefused: Bool { if case .refused = probe { probeTarget != nil } else { false } }

    // MARK: Drafts

    private var request: RequestContext {
        RequestContext(
            referer: URL(string: referer.trimmingCharacters(in: .whitespaces)).flatMap { $0.isWebURL ? $0 : nil },
            userAgent: clean(userAgent),
            headers: headers.compactMap { header in
                guard let name = clean(header.name), !name.contains(":"), !header.value.contains(where: \.isNewline)
                else { return nil }
                let entry = HTTPHeader(name: name, value: header.value)
                // Secret and engine-owned headers have their own places.
                return entry.isSecret || entry.isReserved ? nil : entry
            })
    }

    private var secrets: JobSecrets {
        let basic = user.isEmpty ? nil : JobSecrets.basic(user: user, password: password)
        return JobSecrets(cookie: clean(cookie), authorization: clean(authorizationHeader) ?? basic)
    }

    /// The fields, completed with what the browser gave for this link. What the owner typed counts first.
    private func request(for url: URL) -> RequestContext {
        var result = request
        guard let given = captured[url]?.request else { return result }
        if urls.count > 1 {
            result.referer = result.referer ?? given.referer
            result.userAgent = result.userAgent ?? given.userAgent
        }
        let typed = Set(result.headers.map { $0.name.lowercased() })
        result.headers += given.headers.filter { !typed.contains($0.name.lowercased()) }
        return result
    }

    private func secrets(for url: URL) -> JobSecrets {
        var result = secrets
        guard let given = captured[url]?.secrets else { return result }
        result.cookie = result.cookie ?? given.cookie
        result.authorization = result.authorization ?? given.authorization
        return result
    }

    private func clean(_ text: String) -> String? {
        let value = text.trimmingCharacters(in: .whitespacesAndNewlines)
        return value.isEmpty || value.contains(where: \.isNewline) ? nil : value
    }

    private func torrentDraft(_ url: URL) -> JobDraft {
        let given = captured[url]
        let name = clean(name)
        // A web link that has not been fetched yet is fetched by the queue.
        let preview = torrent.preview(of: url)
        return JobDraft(
            url: preview?.sourceURL ?? url, origin: origin, kind: preview == nil ? given?.kind : .torrent,
            name: name ?? preview?.name ?? given?.name, explicitName: name != nil, mimeType: given?.mimeType,
            destinationDirectory: directory == defaultDirectory ? nil : directory, category: category,
            request: preview == nil ? request(for: url) : RequestContext(),
            secrets: preview == nil ? secrets(for: url) : JobSecrets(),
            speedLimit: speedUnit.bytesPerSecond(speedLimit), startPaused: !startImmediately, torrent: torrent.state(of: url))
    }

    func drafts() -> [JobDraft] {
        let all = urls
        guard canAdd, let first = all.first else { return [] }
        if let url = torrentURL { return [torrentDraft(url)] }
        let typedName = isSingle ? clean(name) : nil
        func draft(_ url: URL, mirrors: [URL] = []) -> JobDraft {
            let given = captured[url]
            return JobDraft(
                url: url, origin: origin, mirrors: mirrors, resolvedURL: given?.resolvedURL,
                name: typedName ?? probedName(url) ?? given?.name, explicitName: typedName != nil,
                expectedSize: probedSize(url) ?? given?.expectedSize,
                mimeType: given?.mimeType,
                destinationDirectory: directory == defaultDirectory ? nil : directory,
                category: category, request: request(for: url), secrets: secrets(for: url),
                connectionPolicy: connections.count == 0 ? nil : connections.policy,
                speedLimit: speedUnit.bytesPerSecond(speedLimit),
                expectedSHA256: isSingle ? clean(sha256)?.lowercased() : nil,
                startPaused: !startImmediately)
        }
        return mirrorMode ? [draft(first, mirrors: Array(all.dropFirst()))] : all.map { draft($0) }
    }

    private func probedName(_ url: URL) -> String? {
        if case .result(let result) = probe, url == probeTarget { result.fileName } else { nil }
    }

    private func probedSize(_ url: URL) -> Int64? {
        if case .result(let result) = probe, url == probeTarget { result.total } else { nil }
    }

    // MARK: Work

    private static func isRefused(_ url: URL, mimeType: String? = nil) -> Bool {
        !Features.streamingVideo && JobKind.stream(url: url, mimeType: mimeType) != nil
    }

    /// Probes the single link, half a second after the last change. Never blocks adding.
    func runProbe(_ queue: any QueueFacade, delay: Duration = .milliseconds(500)) async {
        probe = .idle
        guard let url = probeTarget else { return }
        guard !Self.isRefused(url) else {
            probe = .refused(JobError.streamingUnavailable.message)
            return
        }
        do {
            try await Task.sleep(for: delay)
            probe = .checking
            let result = try await queue.probe(JobRequest(
                sources: [Source(url: url)], destinationDirectory: directory, request: request(for: url),
                inlineSecrets: secrets(for: url)))
            try Task.checkCancellation()
            if TorrentLink.isTorrentType(result.contentType) {
                probe = .idle
                torrentLinks.insert(url)
                return
            }
            probe = Self.isRefused(url, mimeType: result.contentType) ? .refused(JobError.streamingUnavailable.message) : .result(result)
        } catch is CancellationError {
        } catch let error as EngineError {
            probe = .failed(error.message())
        } catch {
            probe = .failed(error.localizedDescription)
        }
    }

    /// Reads the torrent, and asks peers about a magnet link. Never blocks adding.
    func runTorrent(_ queue: any QueueFacade, existing: (TorrentState) -> Job.ID?) async {
        guard let look = torrentLook else { return torrent.reset() }
        let given = captured[look.url]
        await torrent.run(look, JobDraft(url: look.url, origin: origin, kind: given?.kind, mimeType: given?.mimeType,
                                         request: request(for: look.url), secrets: secrets(for: look.url)),
                          queue: queue, existing: existing)
    }

    /// Submits and returns true when nothing is left to tell the owner.
    func submit(_ drafts: [JobDraft], to queue: any QueueFacade) async -> Bool {
        let outcomes = await queue.submit(drafts)
        if addToTop {
            let added = outcomes.compactMap(\.addedID)
            let first = await queue.allJobs().filter { !added.contains($0.id) }.min(by: TableSort.startsBefore)
            if !added.isEmpty, let first { await queue.move(added, before: first.id) }
        }
        duplicates = []
        rejection = nil
        var left: [URL] = []
        for (draft, outcome) in zip(drafts, outcomes) {
            switch outcome {
            case .added: continue
            case .duplicate(let id): duplicates.append((draft, id, false))
            case .duplicateCompleted(let id): duplicates.append((draft, id, true))
            case .rejected(let error): rejection = error.message
            }
            left.append(draft.url)
        }
        // Only what was not added stays in the sheet, so that Add can't add the rest twice.
        if !left.isEmpty, !mirrorMode, torrentURL == nil { linkText = left.map(\.absoluteString).joined(separator: "\n") }
        return left.isEmpty
    }

    func downloadAgain(_ queue: any QueueFacade) async -> Bool {
        // The folder and options may have been changed since.
        let current = Dictionary(drafts().map { ($0.url, $0) }) { first, _ in first }
        let again = duplicates.map { entry in
            var draft = current[entry.draft.url] ?? entry.draft
            draft.allowDuplicate = true
            return draft
        }
        return await submit(again, to: queue)
    }
}

/// The last five folders chosen.
enum RecentFolders {
    static let key = "recentFolders"

    static func list(_ stored: String) -> [String] {
        stored.split(separator: "\n").map(String.init)
    }

    static func adding(_ folder: String, to stored: String) -> String {
        ([folder] + list(stored).filter { $0 != folder }).prefix(5).joined(separator: "\n")
    }
}
