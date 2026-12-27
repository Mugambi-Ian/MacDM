import Foundation
import MacDMModels

/// `host-profiles.json`, at most 500 hosts, least recently used dropped first.
public actor FileHostProfileStore: HostProfileStoring {
    static let capacity = 500
    private static let sizeLimit = 4 * 1024 * 1024
    private let paths: AppPaths
    private var cache: [String: HostProfile]?

    public init(paths: AppPaths) { self.paths = paths }

    public func profile(forHost host: String) async -> HostProfile? {
        var profiles = loaded()
        let key = host.lowercased()
        guard let profile = profiles[key] else { return nil }
        // Being asked for counts as use. It reaches the disk with the next save.
        profiles[key]?.lastUsed = Date.now.roundedToMilliseconds
        cache = profiles
        return profile
    }

    public func save(_ profile: HostProfile) async {
        var profiles = loaded()
        let key = profile.host.lowercased()
        profiles[key] = profile
        while profiles.count > Self.capacity,
              let oldest = profiles.filter({ $0.key != key }).min(by: { $0.value.lastUsed < $1.value.lastUsed }) {
            profiles[oldest.key] = nil
        }
        cache = profiles
        do {
            try StoreFiles.prepareDataDirectory(paths)
            let list = profiles.sorted { $0.key < $1.key }.map(\.value)
            try AtomicFile.write(MacDMJSON.encoder().encode(list), to: paths.hostProfilesFile, permissions: 0o600)
        } catch {
            StoreFiles.log.error("Could not write host-profiles.json: \(error, privacy: .private)")
        }
    }

    public func reset() async {
        cache = [:]
        try? FileManager.default.removeItem(at: paths.hostProfilesFile)
    }

    /// This is only learned behaviour, so a file that cannot be read starts again empty.
    private func loaded() -> [String: HostProfile] {
        if let cache { return cache }
        var profiles: [String: HostProfile] = [:]
        if let data = try? StoreFiles.read(paths.hostProfilesFile, limit: Self.sizeLimit),
           let list = try? MacDMJSON.decoder().decode([HostProfile].self, from: data) {
            for profile in list.prefix(Self.capacity) { profiles[profile.host.lowercased()] = profile }
        }
        cache = profiles
        return profiles
    }
}
