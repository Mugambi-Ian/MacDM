import Foundation

/// What every capture path produces: one draft becomes one job.
public struct JobDraft: Sendable, Equatable {
    public var url: URL
    public var mirrors: [URL]
    /// Where the browser was redirected to, if known. Informational; `url` stays the source.
    public var resolvedURL: URL?
    /// nil: detect from the URL and the server's content type.
    public var kind: JobKind?
    /// Suggested or typed name; it is sanitised when the job is made.
    public var name: String?
    /// True when the owner typed the name, or the browser chose it: the server's does not replace it.
    public var explicitName: Bool
    public var expectedSize: Int64?
    public var mimeType: String?
    /// nil: `Settings.downloadDirectory`, and the job is eligible for category sorting.
    public var destinationDirectory: String?
    /// nil: automatic.
    public var category: Category?
    /// `hasCookie` and `hasAuthorization` are set by the queue from `secrets`.
    public var request: RequestContext
    public var secrets: JobSecrets
    /// nil: `Settings.defaultConnectionPolicy`.
    public var connectionPolicy: ConnectionPolicy?
    public var speedLimit: Int64?
    public var expectedSHA256: String?
    public var priority: Int
    public var startPaused: Bool
    /// "Download Again": skip the duplicate check.
    public var allowDuplicate: Bool
    public var origin: JobOrigin
    public var media: MediaSelection?
    public var postActions: PostActionOverride?
    /// From `TorrentPreview.state`, with the owner's choice of files. nil: the queue asks the torrent client.
    public var torrent: TorrentState?

    public init(url: URL, origin: JobOrigin, mirrors: [URL] = [], resolvedURL: URL? = nil, kind: JobKind? = nil,
                name: String? = nil, explicitName: Bool = false, expectedSize: Int64? = nil, mimeType: String? = nil,
                destinationDirectory: String? = nil, category: Category? = nil,
                request: RequestContext = RequestContext(), secrets: JobSecrets = JobSecrets(),
                connectionPolicy: ConnectionPolicy? = nil, speedLimit: Int64? = nil, expectedSHA256: String? = nil,
                priority: Int = 0, startPaused: Bool = false, allowDuplicate: Bool = false,
                media: MediaSelection? = nil, postActions: PostActionOverride? = nil,
                torrent: TorrentState? = nil) {
        self.url = url
        self.origin = origin
        self.mirrors = mirrors
        self.resolvedURL = resolvedURL
        self.kind = kind
        self.name = name
        self.explicitName = explicitName
        self.expectedSize = expectedSize
        self.mimeType = mimeType
        self.destinationDirectory = destinationDirectory
        self.category = category
        self.request = request
        self.secrets = secrets
        self.connectionPolicy = connectionPolicy
        self.speedLimit = speedLimit
        self.expectedSHA256 = expectedSHA256
        self.priority = priority
        self.startPaused = startPaused
        self.allowDuplicate = allowDuplicate
        self.media = media
        self.postActions = postActions
        self.torrent = torrent
    }
}

extension JobDraft {
    /// The cookie and sign-in that came with the link, wherever the sender put them.
    public var givenSecrets: JobSecrets {
        var result = secrets
        for header in request.headers {
            switch header.name.lowercased() {
            case "cookie": result.cookie = result.cookie ?? header.value
            case "authorization": result.authorization = result.authorization ?? header.value
            default: break
            }
        }
        return result
    }

    /// The downloads that are this file, whatever their links (spec/07 section 2.2): web downloads
    /// with the same file name, and the same size where both are known. A name alone proves
    /// nothing: Update Link compares the files before a byte of an unfinished one is kept.
    private func sameFile(among jobs: [Job]) -> [Job] {
        guard !allowDuplicate, torrent == nil, kind == nil || kind == .http else { return [] }
        let last = url.lastPathComponent == "/" ? "" : url.lastPathComponent
        let wanted = FileName.sanitise(name.flatMap { $0.isEmpty ? nil : $0 } ?? last).lowercased()
        guard !wanted.isEmpty else { return [] }
        let size = expectedSize.flatMap { $0 >= 0 ? $0 : nil }
        return jobs.filter { job in
            guard job.kind == .http, job.torrent == nil, job.name.lowercased() == wanted else { return false }
            if let size, let total = job.totalBytes, size != total { return false }
            return true
        }
    }

    /// The unfinished download that this link is a new address of. Of several, the one that
    /// failed, then the one that has the most.
    public func unfinishedJob(among jobs: [Job]) -> Job? {
        sameFile(among: jobs).filter { $0.status != .completed && $0.status != .processing }.max { first, second in
            if (first.status == .failed) != (second.status == .failed) { return second.status == .failed }
            return first.receivedBytes < second.receivedBytes
        }
    }

    /// The finished download of the file of this link. Of several, the latest.
    public func finishedJob(among jobs: [Job]) -> Job? {
        sameFile(among: jobs).filter { $0.status == .completed }
            .max { ($0.completedAt ?? .distantPast) < ($1.completedAt ?? .distantPast) }
    }
}

/// The result of submitting one draft.
public enum AddOutcome: Sendable, Equatable {
    case added(Job.ID)
    /// An unfinished job has the same primary URL, or any job is the same torrent. The UI selects it.
    case duplicate(existing: Job.ID)
    /// A completed job has the same URL. The UI asks "Download again?" and resubmits with `allowDuplicate`.
    case duplicateCompleted(existing: Job.ID)
    /// Not acceptable: a scheme other than http(s), for example.
    case rejected(JobError)

    public var addedID: Job.ID? { if case .added(let id) = self { id } else { nil } }
}

/// One change to an existing job.
public enum JobEdit: Sendable, Equatable {
    /// Also sets `explicitName`.
    case name(String)
    case destinationDirectory(String)
    case speedLimit(Int64?)
    case connectionPolicy(ConnectionPolicy)
    case expectedSHA256(String?)
    /// Replaces the mirror list.
    case mirrors([URL])
    /// nil: back to automatic.
    case category(Category?)
    case request(RequestContext)
    /// Replaces the stored cookie and authorization; nil members delete.
    case secrets(JobSecrets)
    case media(MediaSelection)
    case postActions(PostActionOverride?)
    /// Which files of a torrent are wanted, and their priorities: `TorrentState.files`, same order.
    /// Ignored once the download is complete, or when nothing is wanted.
    case torrentFiles([TorrentFile])
    /// nil: back to the default from settings.
    case seedPolicy(SeedPolicy?)
    /// Order, limits, super-seeding, and Force Start of a torrent.
    case torrentOptions(TorrentOptions)
}

public enum PartFileDisposition: String, Sendable { case keep, delete }
