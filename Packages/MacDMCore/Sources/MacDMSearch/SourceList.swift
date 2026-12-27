import Foundation
import MacDMModels

/// Adding, changing, and removing sources: the list in settings, the keys in the secret store.
public struct SourceList: Sendable {
    public enum KeyChange: Sendable, Equatable {
        /// Leave the stored key. It is still dropped when the source moves to another host.
        case keep
        /// An empty string removes it.
        case set(String)
    }

    public static let maximumSources = 32

    private let settings: any SettingsStoring
    private let secrets: any SecretStoring

    public init(settings: any SettingsStoring, secrets: any SecretStoring) {
        self.settings = settings
        self.secrets = secrets
    }

    public func all() async throws -> [SearchSource] {
        try await settings.load().searchSources
    }

    public func hasKey(_ id: SearchSource.ID) -> Bool {
        ((try? secrets.get(.searchAPIKey(sourceID: id))) ?? nil)?.isEmpty == false
    }

    /// True when a key typed for one address would be dropped by moving to `url`.
    public static func changesHost(from old: URL, to url: URL) -> Bool {
        old.scheme?.lowercased() != url.scheme?.lowercased()
            && !(old.scheme?.lowercased() == "http" && url.scheme?.lowercased() == "https")
            || old.host()?.lowercased() != url.host()?.lowercased() || old.port != url.port
    }

    /// Adds the source or replaces the one with its id. Returns the list as stored.
    @discardableResult
    public func save(_ source: SearchSource, key: KeyChange) async throws -> [SearchSource] {
        try SourceAddress.check(source.baseURL)
        let stored = try await settings.load().searchSources
        let previous = stored.first { $0.id == source.id }
        guard previous != nil || stored.count < Self.maximumSources else { throw SearchError.limitReached }
        let entry = SecretKey.searchAPIKey(sourceID: source.id)
        // The key goes first: a source must never be saved pointing at a new host with the old key.
        let oldKey = try secrets.get(entry)
        switch key {
        case .set(let value):
            let value = value.trimmingCharacters(in: .whitespacesAndNewlines)
            guard value.utf8.count <= SourceAddress.maximumKeyBytes else { throw SearchError.keyUnavailable }
            try secrets.set(value.isEmpty ? nil : value, for: entry)
        case .keep:
            if let previous, Self.changesHost(from: previous.baseURL, to: source.baseURL) {
                try secrets.set(nil, for: entry)
            }
        }
        do {
            return try await settings.update { settings in
                if let index = settings.searchSources.firstIndex(where: { $0.id == source.id }) {
                    settings.searchSources[index] = source
                } else {
                    settings.searchSources.append(source)
                }
            }.searchSources
        } catch {
            // The source is still the old one, so it gets its old key back.
            try? secrets.set(oldKey, for: entry)
            throw error
        }
    }

    @discardableResult
    public func setEnabled(_ enabled: Bool, _ id: SearchSource.ID) async throws -> [SearchSource] {
        try await settings.update { settings in
            if let index = settings.searchSources.firstIndex(where: { $0.id == id }) {
                settings.searchSources[index].enabled = enabled
            }
        }.searchSources
    }

    @discardableResult
    public func remove(_ id: SearchSource.ID) async throws -> [SearchSource] {
        try secrets.set(nil, for: .searchAPIKey(sourceID: id))
        return try await settings.update { settings in
            settings.searchSources.removeAll { $0.id == id }
        }.searchSources
    }
}
