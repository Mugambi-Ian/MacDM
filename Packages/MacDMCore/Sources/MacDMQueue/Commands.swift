import Foundation
import MacDMModels

// Making jobs from drafts, editing them, and replacing their links.
extension QueueController {
    // MARK: Adding

    struct AddIndex {
        /// By `duplicateKey` of the primary link.
        var ids: [String: [Job.ID]] = [:]
        var nextQueueIndex = 1

        mutating func add(_ job: Job) {
            if let url = job.primaryURL { ids[QueueController.duplicateKey(url), default: []].append(job.id) }
            nextQueueIndex = max(nextQueueIndex, job.queueIndex + 1)
        }
    }

    private func currentAddIndex() -> AddIndex {
        if let addIndex { return addIndex }
        var new = AddIndex()
        for job in jobs.values { new.add(job) }
        addIndex = new
        return new
    }

    /// The archive set of the new job is worked out by `submit`, once for all.
    func accept(_ draft: JobDraft) -> AddOutcome {
        guard !isShutDown else { return .rejected(JobError(code: "shuttingDown", message: "MacDM is quitting.")) }
        if draft.torrent != nil { return acceptTorrent(draft) }
        guard let (url, urlAuthorization) = Self.webURL(draft.url) else {
            return .rejected(EngineError.invalidURL.jobError())
        }
        let isTorrent = torrents != nil && TorrentLink.isTorrent(url, mimeType: draft.mimeType)
        let kind = draft.kind ?? (isTorrent ? .torrent : JobKind.stream(url: url, mimeType: draft.mimeType) ?? .http)
        if kind == .torrent, torrents == nil { return .rejected(.torrentsUnavailable) }
        // Taken as a file, a playlist would be a "completed" download without the video.
        if kind.isStream, !environment.streamingVideo { return .rejected(.streamingUnavailable) }
        if !draft.allowDuplicate {
            let matches = orderedJobs(currentAddIndex().ids[Self.duplicateKey(url)] ?? [])
            if let unfinished = matches.first(where: { $0.status != .completed }) {
                return .duplicate(existing: unfinished.id)
            }
            if let completed = matches.first { return .duplicateCompleted(existing: completed.id) }
        }

        let destination = draft.destinationDirectory ?? settings.downloadDirectory
        guard destination.hasPrefix("/") else {
            return .rejected(JobError(code: "invalidDestination", message: "The destination folder is not valid."))
        }
        var hash: String?
        if let expected = draft.expectedSHA256 {
            guard let normalised = Self.sha256(expected) else {
                return .rejected(JobError(code: "invalidChecksum", message: "The checksum is not a SHA-256 value."))
            }
            hash = normalised
        }

        var secrets = draft.secrets
        var request = draft.request
        for header in request.headers {
            switch header.name.lowercased() {
            case "cookie": secrets.cookie = secrets.cookie ?? header.value
            case "authorization": secrets.authorization = secrets.authorization ?? header.value
            default: break
            }
        }
        secrets.authorization = secrets.authorization ?? urlAuthorization
        request.headers.removeAll { $0.isSecret || $0.isReserved }
        request.hasCookie = secrets.cookie != nil
        request.hasAuthorization = secrets.authorization != nil

        let id = UUID()
        if !secrets.isEmpty {
            do {
                try secretStore.setJobSecrets(secrets, for: id)
            } catch {
                try? secretStore.removeAll(forJob: id)
                return .rejected(JobError(code: "secretStoreFailed", message: "The sign-in details could not be saved."))
            }
        }

        let container = draft.media?.container ?? settings.mediaContainer
        let name = Self.name(for: draft, url: url, kind: kind, container: container)
        let job = Job(
            id: id, kind: kind, name: name, explicitName: draft.explicitName && draft.name != nil,
            sources: [Source(url: url)] + Self.mirrors(draft.mirrors, excluding: url),
            destinationDirectory: destination,
            totalBytes: draft.expectedSize.flatMap { $0 >= 0 ? $0 : nil },
            status: draft.startPaused ? .paused : .queued,
            category: draft.category, autoCategory: draft.category == nil, priority: draft.priority,
            queueIndex: currentAddIndex().nextQueueIndex,
            connectionPolicy: draft.connectionPolicy ?? settings.defaultConnectionPolicy,
            speedLimit: draft.speedLimit.flatMap { $0 > 0 ? $0 : nil },
            request: request, expectedSHA256: hash, origin: draft.origin, postActions: draft.postActions,
            media: kind == .http || kind == .torrent ? nil : draft.media ?? MediaSelection(container: container))
        var index = currentAddIndex()
        addIndex = nil
        index.add(job)
        jobs[id] = job
        addIndex = index
        persist(job)
        emit(.jobChanged(job))
        summaryChanged()
        return .added(id)
    }

    // MARK: Editing

    func apply(_ edit: JobEdit, to id: Job.ID) {
        guard let job = jobs[id] else { return }
        // Once the bytes are complete the file is being, or has been, put in place.
        let isSettled = job.status == .processing || job.status == .completed

        switch edit {
        case .name(let text):
            guard !isSettled else { return }
            let name = FileName.sanitise(text)
            change(id) {
                $0.name = name
                $0.explicitName = true
                if $0.autoCategory { $0.category = .classify(fileName: name) }
            }
            assignArchiveSets(in: job.destinationDirectory)
            relaunchTorrent(id)
        case .destinationDirectory(let directory):
            // The engine already holds the old folder while the job runs.
            guard !isSettled, job.status != .running, directory.hasPrefix("/"), fileWork[id] == nil else { return }
            // What a torrent has so far goes along: `moveTorrent`.
            if job.torrent != nil, job.receivedBytes > 0 { return }
            guard directory != job.destinationDirectory else { return }
            change(id) { $0.destinationDirectory = directory }
            // Received bytes stay where they are, and are moved when the download is complete, even to
            // another volume (`FinaliseStage`).
            forgetEmptyPart(of: id)
            assignArchiveSets(in: job.destinationDirectory)
            assignArchiveSets(in: directory)
        case .speedLimit(let limit):
            change(id) { $0.speedLimit = limit.flatMap { $0 > 0 ? $0 : nil } }
        case .connectionPolicy(let policy):
            change(id) { $0.connectionPolicy = policy }
        case .expectedSHA256(let text):
            if let text {
                guard let hash = Self.sha256(text) else { return }
                change(id) { $0.expectedSHA256 = hash }
            } else {
                change(id) { $0.expectedSHA256 = nil }
            }
        case .mirrors(let urls):
            guard let primary = job.primaryURL else { return }
            change(id) { $0.sources = Array($0.sources.prefix(1)) + Self.mirrors(urls, excluding: primary) }
        case .category(let category):
            change(id) {
                $0.autoCategory = category == nil
                $0.category = category ?? .classify(fileName: $0.name)
            }
        case .request(var request):
            // The secret flags follow the secret store, not the caller.
            request.headers.removeAll { $0.isSecret || $0.isReserved }
            request.hasCookie = job.request.hasCookie
            request.hasAuthorization = job.request.hasAuthorization
            change(id) { $0.request = request }
        case .secrets(let secrets):
            do { try secretStore.setJobSecrets(secrets, for: id) } catch { return }
            change(id) {
                $0.request.hasCookie = secrets.cookie != nil
                $0.request.hasAuthorization = secrets.authorization != nil
            }
        case .media(let selection):
            guard job.kind.isStream else { return }
            change(id) { $0.media = selection }
        case .postActions(let actions):
            change(id) { $0.postActions = actions }
        case .torrentFiles(let files):
            guard !isSettled else { return }
            selectFiles(files, of: id)
        case .seedPolicy(let policy):
            setSeedPolicy(policy, of: id)
        case .torrentOptions(let options):
            setTorrentOptions(options, of: id)
        }
    }

    /// Set ids depend on which other names are bound for the same folder (spec/09 section 5.1).
    func assignArchiveSets(in directory: String) {
        let members = jobs.values.filter { $0.destinationDirectory == directory }
        // Only names with the same base can belong together, so only those are compared.
        var names: [String: [String]] = [:]
        for job in members {
            if let base = ArchiveSet.identify(fileName: job.name)?.base { names[base.lowercased(), default: []].append(job.name) }
        }
        for job in members {
            let base = ArchiveSet.identify(fileName: job.name)?.base.lowercased()
            let setID = ArchiveSet.setID(fileName: job.name, directory: directory, siblings: base.flatMap { names[$0] } ?? [])
            change(job.id) { $0.archiveSetID = setID }
        }
    }

    // MARK: Update Link (spec/01 section 8.4)

    func replaceLink(_ id: Job.ID, with newURL: URL) async throws {
        guard let (url, authorization) = Self.webURL(newURL) else { throw EngineError.invalidURL }
        guard !isShutDown, let job = jobs[id], let old = job.primaryURL else { throw EngineError.jobNotFound }
        guard job.torrent == nil else { throw EngineError.invalidURL }

        if let run = runs[id] {
            guard run.phase == .downloading, run.backend == .http else { throw EngineError.jobAlreadyRunning }
            // Before the engine saves the new link: a crash in between must not leave the old secrets
            // with it. The link keeps its sign-in here, which the engine needs for the check.
            let saved = try secretStore.jobSecrets(id)
            let secrets = Self.secrets(saved, from: old, to: url, authorization: authorization)
            try secretStore.setJobSecrets(secrets, for: id)
            do {
                try await engine.replaceSource(id, old: old, new: newURL.absoluteURL)
            } catch {
                try? secretStore.setJobSecrets(saved, for: id)
                throw error
            }
            setPrimary(url, of: id, secrets)
            return
        }

        let saved = try secretStore.jobSecrets(id)
        let secrets = Self.secrets(saved, from: old, to: url, authorization: authorization)

        // Media pieces are checked against the new playlist by the media downloader itself.
        guard job.kind == .http else {
            try secretStore.setJobSecrets(secrets, for: id)
            setPrimary(url, of: id, secrets)
            return
        }

        var request = JobRequest(job: job)
        request.sources = [Source(url: url)]
        request.inlineSecrets = secrets
        let probe = try await engine.probe(request)

        guard let current = jobs[id] else { throw EngineError.jobNotFound }
        guard runs[id] == nil else { throw EngineError.jobAlreadyRunning }
        let state = try resumeStore.load(id)
        let knownSize = if let state { state.total } else { current.totalBytes }
        if let knownSize, probe.total != knownSize { throw EngineError.sourceMismatch }
        if var state, let isSame = Self.isSameFile(state, probe) {
            guard isSame else { throw EngineError.sourceMismatch }
            state.etag = probe.etag ?? state.etag
            state.lastModified = probe.lastModified ?? state.lastModified
            let source = SourceResume(originalURL: url, finalURL: probe.finalURL, etag: probe.etag,
                                      lastModified: probe.lastModified)
            if state.sources.isEmpty { state.sources = [source] } else { state.sources[0] = source }
            state.updatedAt = Date.now.roundedToMilliseconds
            try secretStore.setJobSecrets(secrets, for: id)
            do { try resumeStore.save(state) } catch {
                try? secretStore.setJobSecrets(saved, for: id)
                throw error
            }
        } else {
            // Nothing to compare: the sidecar must not vouch for the link, so that the engine compares
            // the bytes themselves when the download goes on.
            try secretStore.setJobSecrets(secrets, for: id)
        }
        setPrimary(url, of: id, secrets)
    }

    /// What goes with the new link: a sign-in and cookies stay with the site they were given for.
    private static func secrets(_ saved: JobSecrets, from old: URL, to new: URL, authorization: String?) -> JobSecrets {
        var result = new.keepsSecrets(of: old) ? saved : JobSecrets()
        result.authorization = authorization ?? result.authorization
        return result
    }

    /// nil when the server offers nothing to compare. The same rules as the engine's: strong tags
    /// decide when both sides have one, otherwise the dates do.
    private static func isSameFile(_ state: ResumeState, _ probe: ProbeResult) -> Bool? {
        func strong(_ tag: String?) -> String? { tag.flatMap { $0.hasPrefix("W/") || $0.isEmpty ? nil : $0 } }
        if let saved = strong(state.etag), let new = strong(probe.etag) { return saved == new }
        if let saved = state.lastModified, let new = probe.lastModified { return saved == new }
        return nil
    }

    private func setPrimary(_ url: URL, of id: Job.ID, _ secrets: JobSecrets) {
        change(id) {
            if $0.sources.isEmpty { $0.sources = [Source(url: url)] } else { $0.sources[0] = Source(url: url) }
            $0.request.hasCookie = secrets.cookie != nil
            $0.request.hasAuthorization = secrets.authorization != nil
        }
    }

    // MARK: Parsing

    /// An http or https link with a host. User information is split off as a Basic authorization value.
    static func webURL(_ url: URL) -> (url: URL, authorization: String?)? {
        guard var parts = URLComponents(url: url.absoluteURL, resolvingAgainstBaseURL: false),
              let scheme = parts.scheme?.lowercased(), scheme == "http" || scheme == "https",
              let host = parts.host, !host.isEmpty
        else { return nil }
        var authorization: String?
        if parts.user != nil || parts.password != nil {
            authorization = JobSecrets.basic(user: parts.user ?? "", password: parts.password ?? "")
            parts.user = nil
            parts.password = nil
        }
        guard let clean = parts.url else { return nil }
        return (clean, authorization)
    }

    /// Ignores what never changes which file is served: letter case of scheme and host, the
    /// default port, and the fragment.
    static func duplicateKey(_ url: URL) -> String {
        guard var parts = URLComponents(url: url, resolvingAgainstBaseURL: false) else { return url.absoluteString }
        parts.scheme = parts.scheme?.lowercased()
        parts.host = parts.host?.lowercased()
        if (parts.scheme == "http" && parts.port == 80) || (parts.scheme == "https" && parts.port == 443) { parts.port = nil }
        parts.fragment = nil
        if parts.path.isEmpty { parts.path = "/" }
        return parts.string ?? url.absoluteString
    }

    private static func mirrors(_ urls: [URL], excluding primary: URL) -> [Source] {
        var seen: Set<String> = [duplicateKey(primary)]
        return urls.compactMap { webURL($0)?.url }
            .filter { seen.insert(duplicateKey($0)).inserted }
            .map { Source(url: $0, role: .mirror) }
    }

    private static func name(for draft: JobDraft, url: URL, kind: JobKind, container: MediaContainer) -> String {
        let suggested = draft.name.flatMap { $0.isEmpty ? nil : $0 }
        let last = url.lastPathComponent == "/" ? "" : url.lastPathComponent
        var name = FileName.sanitise(suggested ?? last)
        guard kind.isStream else { return name }
        // The merged file is a video, whatever the playlist is called.
        if suggested == nil, ["m3u8", "mpd"].contains(url.pathExtension.lowercased()) {
            name = FileName.sanitise((last as NSString).deletingPathExtension)
        }
        if !["mp4", "mkv"].contains((name as NSString).pathExtension.lowercased()) {
            name = FileName.sanitise(name + "." + container.rawValue)
        }
        return name
    }

    static func sha256(_ text: String) -> String? {
        let value = text.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return value.utf8.count == 64 && value.allSatisfy(\.isHexDigit) ? value : nil
    }
}
