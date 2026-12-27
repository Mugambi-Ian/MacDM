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

    public init(url: URL, origin: JobOrigin, mirrors: [URL] = [], resolvedURL: URL? = nil, kind: JobKind? = nil,
                name: String? = nil, explicitName: Bool = false, expectedSize: Int64? = nil, mimeType: String? = nil,
                destinationDirectory: String? = nil, category: Category? = nil,
                request: RequestContext = RequestContext(), secrets: JobSecrets = JobSecrets(),
                connectionPolicy: ConnectionPolicy? = nil, speedLimit: Int64? = nil, expectedSHA256: String? = nil,
                priority: Int = 0, startPaused: Bool = false, allowDuplicate: Bool = false,
                media: MediaSelection? = nil, postActions: PostActionOverride? = nil) {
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
    }
}

/// The result of submitting one draft.
public enum AddOutcome: Sendable, Equatable {
    case added(Job.ID)
    /// An unfinished job has the same primary URL. The UI selects it.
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
}

public enum PartFileDisposition: String, Sendable { case keep, delete }
