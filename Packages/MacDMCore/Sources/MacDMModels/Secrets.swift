import Foundation

public enum SecretKey: Hashable, Sendable {
    case jobCookie(UUID), jobAuthorization(UUID), jobPassword(UUID)
    case proxyPassword, webhookURL
    case archivePassword(setID: String)
    /// The API key of one torrent search source.
    case searchAPIKey(sourceID: UUID)

    /// Key string used as the Keychain account and in `secrets.json`.
    public var account: String {
        switch self {
        case .jobCookie(let id): "job.\(id.uuidString).cookie"
        case .jobAuthorization(let id): "job.\(id.uuidString).authorization"
        case .jobPassword(let id): "job.\(id.uuidString).password"
        case .proxyPassword: "proxy.password"
        case .webhookURL: "webhook.url"
        case .archivePassword(let setID): "archive.\(setID)"
        case .searchAPIKey(let id): "search.\(id.uuidString).apikey"
        }
    }

    /// Reverses `account`; needed to move entries from the file store to the Keychain.
    public init?(account: String) {
        switch account {
        case "proxy.password": self = .proxyPassword
        case "webhook.url": self = .webhookURL
        default:
            if account.hasPrefix("archive."), account.count > 8 {
                self = .archivePassword(setID: String(account.dropFirst(8)))
                return
            }
            let parts = account.split(separator: ".", omittingEmptySubsequences: false)
            if parts.count == 3, parts[0] == "search", parts[2] == "apikey", let id = UUID(uuidString: String(parts[1])) {
                self = .searchAPIKey(sourceID: id)
                return
            }
            guard parts.count == 3, parts[0] == "job", let id = UUID(uuidString: String(parts[1])) else { return nil }
            switch parts[2] {
            case "cookie": self = .jobCookie(id)
            case "authorization": self = .jobAuthorization(id)
            case "password": self = .jobPassword(id)
            default: return nil
            }
        }
    }

    public static func all(forJob id: Job.ID) -> [SecretKey] { [.jobCookie(id), .jobAuthorization(id), .jobPassword(id)] }
}

public protocol SecretStoring: Sendable {
    func get(_ key: SecretKey) throws -> String?
    /// nil deletes.
    func set(_ value: String?, for key: SecretKey) throws
    func removeAll(forJob id: Job.ID) throws
}

extension SecretStoring {
    public func jobSecrets(_ id: Job.ID) throws -> JobSecrets {
        JobSecrets(cookie: try get(.jobCookie(id)), authorization: try get(.jobAuthorization(id)))
    }

    public func setJobSecrets(_ secrets: JobSecrets, for id: Job.ID) throws {
        try set(secrets.cookie, for: .jobCookie(id))
        try set(secrets.authorization, for: .jobAuthorization(id))
    }
}
