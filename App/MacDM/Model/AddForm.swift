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
    }

    /// The media form (spec/08 section 6) is chosen here.
    enum Variant: Equatable { case file, media }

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

    let origin: JobOrigin
    /// A folder other than the default makes the job skip category sorting.
    let defaultDirectory: String

    init(request: AddRequest, defaultDirectory: String) {
        linkText = request.urls.map(\.absoluteString).joined(separator: "\n")
        category = request.category
        name = request.name ?? ""
        referer = request.referrer?.absoluteString ?? ""
        origin = request.origin
        mayCheck = request.origin != .urlScheme
        directory = defaultDirectory
        self.defaultDirectory = defaultDirectory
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

    var variant: Variant {
        // `.media` once the media sheet exists; stream links use the file form until then.
        .file
    }

    var isHashValid: Bool {
        let hash = sha256.trimmingCharacters(in: .whitespaces)
        return hash.isEmpty || (hash.count == 64 && hash.allSatisfy(\.isHexDigit))
    }

    var isLimitValid: Bool {
        speedLimit.trimmingCharacters(in: .whitespaces).isEmpty || speedUnit.bytesPerSecond(speedLimit) != nil
    }

    var canAdd: Bool { !urls.isEmpty && isHashValid && isLimitValid }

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

    private func clean(_ text: String) -> String? {
        let value = text.trimmingCharacters(in: .whitespacesAndNewlines)
        return value.isEmpty || value.contains(where: \.isNewline) ? nil : value
    }

    func drafts() -> [JobDraft] {
        let all = urls
        guard canAdd, let first = all.first else { return [] }
        let typedName = isSingle ? clean(name) : nil
        func draft(_ url: URL, mirrors: [URL] = []) -> JobDraft {
            JobDraft(
                url: url, origin: origin, mirrors: mirrors,
                name: typedName ?? probedName(url), explicitName: typedName != nil,
                expectedSize: probedSize(url),
                destinationDirectory: directory == defaultDirectory ? nil : directory,
                category: category, request: request, secrets: secrets,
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

    /// Probes the single link, half a second after the last change. Never blocks adding.
    func runProbe(_ queue: any QueueFacade, delay: Duration = .milliseconds(500)) async {
        probe = .idle
        guard let url = probeTarget else { return }
        do {
            try await Task.sleep(for: delay)
            probe = .checking
            let result = try await queue.probe(JobRequest(
                sources: [Source(url: url)], destinationDirectory: directory, request: request, inlineSecrets: secrets))
            try Task.checkCancellation()
            probe = .result(result)
        } catch is CancellationError {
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
        let again = duplicates.map { entry in
            var draft = entry.draft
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
