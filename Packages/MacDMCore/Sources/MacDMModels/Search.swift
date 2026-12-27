import Foundation

// Torrent search (spec/13 section 18).

/// One Torznab-compatible address the owner added. Its API key is never part of this value: it lives
/// in the secret store under `SecretKey.searchAPIKey`.
public struct SearchSource: Codable, Sendable, Equatable, Identifiable {
    public var id: UUID
    public var displayName: String
    public var baseURL: URL
    public var enabled: Bool

    public init(id: UUID = UUID(), displayName: String, baseURL: URL, enabled: Bool = true) {
        self.id = id
        self.displayName = displayName
        self.baseURL = baseURL
        self.enabled = enabled
    }

    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(UUID.self, forKey: .id)
        baseURL = try c.decode(URL.self, forKey: .baseURL)
        displayName = try c.value(.displayName, or: "")
        enabled = try c.value(.enabled, or: true)
    }
}
