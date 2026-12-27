import Foundation
import MacDMModels

/// Crash-safe replacement of a file: temporary file in the same directory, `fsync`, `rename`,
/// `fsync` of the directory (spec/02 section 4.1).
public enum AtomicFile {
    /// `permissions` applies to the new file, for example `0o600` for secrets.
    public static func write(_ data: Data, to url: URL, permissions: UInt16 = 0o644) throws { fatalError("WP2") }
}

/// Something the owner must be told once after loading (spec/02 section 4.2).
public enum StoreNotice: Sendable, Equatable {
    case recoveredFromBackup
    /// The damaged file was moved here and the list starts empty.
    case startedEmpty(corruptFile: URL)
    /// Written by a newer MacDM; nothing will be saved.
    case readOnlyNewerSchema(version: Int)
}

/// `jobs.json`, with every job held in memory and debounced writes.
public actor FileJobStore: JobStoring {
    public init(paths: AppPaths, clock: any Clock<Duration> = ContinuousClock()) { fatalError("WP2") }
    public func loadAll() async throws -> [Job] { fatalError("WP2") }
    public func upsert(_ job: Job) async { fatalError("WP2") }
    public func remove(_ id: Job.ID) async { fatalError("WP2") }
    public func flush() async throws { fatalError("WP2") }
    /// Set by `loadAll`.
    public func notice() async -> StoreNotice? { fatalError("WP2") }
}

/// `resume/<jobID>.json`.
public final class FileResumeStore: ResumeStoring {
    public init(paths: AppPaths) { fatalError("WP2") }
    public func load(_ id: Job.ID) throws -> ResumeState? { fatalError("WP2") }
    public func save(_ state: ResumeState) throws { fatalError("WP2") }
    public func delete(_ id: Job.ID) { fatalError("WP2") }
    /// Deletes sidecars older than 30 days that belong to no job in `known`.
    public func deleteOrphans(keeping known: Set<Job.ID>, now: Date = .now) throws { fatalError("WP2") }
}

/// `settings.json`.
public actor FileSettingsStore: SettingsStoring {
    public init(paths: AppPaths, clock: any Clock<Duration> = ContinuousClock()) { fatalError("WP2") }
    /// True before the first save: used to offer the HyperDM import.
    public nonisolated var isFirstLaunch: Bool { fatalError("WP2") }
    public func load() async throws -> Settings { fatalError("WP2") }
    public func save(_ settings: Settings) async { fatalError("WP2") }
    public func flush() async throws { fatalError("WP2") }
}

/// `host-profiles.json`, at most 500 hosts, least recently used dropped first.
public actor FileHostProfileStore: HostProfileStoring {
    public init(paths: AppPaths) { fatalError("WP2") }
    public func profile(forHost host: String) async -> HostProfile? { fatalError("WP2") }
    public func save(_ profile: HostProfile) async { fatalError("WP2") }
    public func reset() async { fatalError("WP2") }
}

/// Login keychain, service `local.macdm.app`. For builds with a stable signature.
public final class KeychainSecretStore: SecretStoring {
    public init(service: String = "local.macdm.app") { fatalError("WP2") }
    public func get(_ key: SecretKey) throws -> String? { fatalError("WP2") }
    public func set(_ value: String?, for key: SecretKey) throws { fatalError("WP2") }
    public func removeAll(forJob id: Job.ID) throws { fatalError("WP2") }
}

/// `secrets.json`, mode 0600. For ad-hoc signed builds.
public final class FileSecretStore: SecretStoring {
    public init(paths: AppPaths) { fatalError("WP2") }
    public func get(_ key: SecretKey) throws -> String? { fatalError("WP2") }
    public func set(_ value: String?, for key: SecretKey) throws { fatalError("WP2") }
    public func removeAll(forJob id: Job.ID) throws { fatalError("WP2") }
}

public enum SecretStores {
    /// Inspects this process's code signature, picks the store, and moves entries from the file to
    /// the keychain once when switching (spec/02 section 6).
    public static func forCurrentProcess(paths: AppPaths) throws -> any SecretStoring { fatalError("WP2") }
}

/// The advisory `flock` that keeps a second copy from running. Released on `deinit` or exit.
public final class SingleInstanceLock: Sendable {
    /// nil when another process holds the lock.
    public init?(paths: AppPaths) throws { fatalError("WP2") }
}

/// Finds ffmpeg, 7zz, and the other external tools (spec/08 section 5, spec/09 section 5.3).
/// Lives here because both the media and post-processing modules need it.
public actor ToolLocator: ToolLocating {
    public init() {}
    public func locate(_ tool: ExternalTool, preferredPath: String?) async -> ToolLocation? { fatalError("WP18") }
}
