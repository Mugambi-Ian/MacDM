import Foundation
import MacDMMedia
import MacDMModels
import Observation

/// The Add sheet's state and rules.
@Observable @MainActor
final class AddForm {
    enum Probe: Equatable {
        case idle, checking
        case result(ProbeResult)
        case stream(Stream)
        case failed(String)
        /// Trying it anyway could only fail: a protected or live stream.
        case refused(String)
    }

    /// A video stream, and what of it is downloaded. The media form (spec/08 section 6) will let the
    /// owner choose; until then it is the default selection.
    struct Stream: Equatable {
        var url: URL
        var title: String?
        var height: Int?
        var duration: Duration?
        var selection: MediaSelection
        /// Set when only the server's content type said that it is a stream.
        var mimeType: String?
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
            if !trimmed.contains(where: \.isWhitespace), let url = URL(string: trimmed), url.isWebURL {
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
    /// The link that is checked, or would be if the owner asks.
    var checkable: URL? { isSingle ? urls.first : nil }
    var probeTarget: URL? { mayCheck ? checkable : nil }
    /// Shows the "Check Link" button.
    var offersCheck: Bool { !mayCheck && checkable != nil }

    /// Whether the browser's cookies or sign-in go with one of the links.
    var sendsBrowserSecrets: Bool {
        urls.contains { captured[$0].map { !$0.secrets.isEmpty } ?? false }
    }

    private static let streamTypes: Set<String> = [
        "application/vnd.apple.mpegurl", "application/x-mpegurl", "audio/mpegurl", "application/dash+xml",
    ]

    static func isStream(_ url: URL) -> Bool { ["m3u8", "mpd"].contains(url.pathExtension.lowercased()) }

    static func isStreamType(_ type: String?) -> Bool {
        type?.lowercased().split(separator: ";").first.map {
            streamTypes.contains($0.trimmingCharacters(in: .whitespaces))
        } ?? false
    }

    var isHashValid: Bool {
        let hash = sha256.trimmingCharacters(in: .whitespaces)
        return hash.isEmpty || (hash.count == 64 && hash.allSatisfy(\.isHexDigit))
    }

    var isLimitValid: Bool {
        speedLimit.trimmingCharacters(in: .whitespaces).isEmpty || speedUnit.bytesPerSecond(speedLimit) != nil
    }

    var canAdd: Bool { !urls.isEmpty && isHashValid && isLimitValid && !isRefused }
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

    func drafts() -> [JobDraft] {
        let all = urls
        guard canAdd, let first = all.first else { return [] }
        let typedName = isSingle ? clean(name) : nil
        func draft(_ url: URL, mirrors: [URL] = []) -> JobDraft {
            let given = captured[url]
            return JobDraft(
                url: url, origin: origin, mirrors: mirrors, resolvedURL: given?.resolvedURL,
                name: typedName ?? probedName(url) ?? given?.name, explicitName: typedName != nil,
                expectedSize: probedSize(url) ?? given?.expectedSize,
                mimeType: stream(url)?.mimeType ?? given?.mimeType,
                destinationDirectory: directory == defaultDirectory ? nil : directory,
                category: category, request: request(for: url), secrets: secrets(for: url),
                connectionPolicy: connections.count == 0 ? nil : connections.policy,
                speedLimit: speedUnit.bytesPerSecond(speedLimit),
                expectedSHA256: isSingle ? clean(sha256)?.lowercased() : nil,
                startPaused: !startImmediately, media: stream(url)?.selection)
        }
        return mirrorMode ? [draft(first, mirrors: Array(all.dropFirst()))] : all.map { draft($0) }
    }

    private func stream(_ url: URL) -> Stream? {
        if case .stream(let stream) = probe, stream.url == url { stream } else { nil }
    }

    private func probedName(_ url: URL) -> String? {
        if case .result(let result) = probe, url == probeTarget { result.fileName } else { nil }
    }

    private func probedSize(_ url: URL) -> Int64? {
        if case .result(let result) = probe, url == probeTarget { result.total } else { nil }
    }

    // MARK: Work

    /// Probes the single link, half a second after the last change. Never blocks adding.
    func runProbe(_ queue: any QueueFacade, settings: Settings = Settings(), delay: Duration = .milliseconds(500)) async {
        probe = .idle
        guard let url = probeTarget else { return }
        do {
            try await Task.sleep(for: delay)
            probe = .checking
            var mimeType: String?
            if !Self.isStream(url) {
                let result = try await queue.probe(JobRequest(
                    sources: [Source(url: url)], destinationDirectory: directory, request: request(for: url),
                    inlineSecrets: secrets(for: url)))
                try Task.checkCancellation()
                guard Self.isStreamType(result.contentType) else {
                    probe = .result(result)
                    return
                }
                mimeType = result.contentType
            }
            let manifest = try await queue.inspect(url, context: request(for: url), secrets: secrets(for: url))
            try Task.checkCancellation()
            let selection = MediaDefaults.selection(for: manifest, settings: settings)
            probe = .stream(Stream(
                url: url, title: manifest.title,
                height: manifest.videoOptions.first { $0.id == selection.videoID }?.height,
                duration: manifest.duration, selection: selection, mimeType: mimeType))
        } catch is CancellationError {
        } catch let error as EngineError where error.refusesStream {
            if !Task.isCancelled { probe = .refused(error.message()) }
        } catch let error as EngineError {
            probe = .failed(error.message())
        } catch {
            probe = .failed(error.localizedDescription)
        }
    }

    /// Submits and returns true when nothing is left to tell the owner.
    func submit(_ drafts: [JobDraft], to queue: any QueueFacade) async -> Bool {
        let outcomes = await queue.submit(drafts)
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
        if !left.isEmpty, !mirrorMode { linkText = left.map(\.absoluteString).joined(separator: "\n") }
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

private extension EngineError {
    var refusesStream: Bool {
        switch self {
        case .drmProtected, .liveStreamUnsupported: true
        default: false
        }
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
