import Foundation
import MacDMModels
import Synchronization

/// `settings.json`.
public actor FileSettingsStore: SettingsStoring {
    private static let sizeLimit = 16 * 1024 * 1024
    private let paths: AppPaths
    private let clock: any Clock<Duration>
    private let firstLaunch: Mutex<Bool>

    private var current: Settings?
    private var dirty = false
    private var pendingWrite: Task<Void, Never>?

    public init(paths: AppPaths, clock: any Clock<Duration> = ContinuousClock()) {
        self.paths = paths
        self.clock = clock
        firstLaunch = Mutex(!FileManager.default.fileExists(atPath: paths.settingsFile.path(percentEncoded: false)))
    }

    /// True before the first save: used to offer the HyperDM import.
    public nonisolated var isFirstLaunch: Bool { firstLaunch.withLock { $0 } }

    /// Defaults when there is no file. A damaged file throws; `setAsideDamagedFile` gets past that.
    public func load() async throws -> Settings { try stored() }

    private func stored() throws -> Settings {
        if let current { return current }
        guard let data = try StoreFiles.read(paths.settingsFile, limit: Self.sizeLimit) else {
            return Settings(paths: paths)
        }
        let settings = try decode(data)
        current = settings
        return settings
    }

    @discardableResult
    public func update(_ change: @Sendable (inout Settings) -> Void) async throws -> Settings {
        var settings = try stored()
        change(&settings)
        firstLaunch.withLock { $0 = false }
        guard settings != current else { return settings }
        current = settings
        dirty = true
        scheduleWrite()
        return settings
    }

    public func flush() async throws { try writeIfDirty() }

    /// After `load` has thrown: moves the file aside, so that `load` answers with the defaults and
    /// `update` works again. nil when the file is readable or could not be read at all for another reason.
    public func setAsideDamagedFile() async throws -> URL? {
        guard current == nil else { return nil }
        do {
            if let data = try StoreFiles.read(paths.settingsFile, limit: Self.sizeLimit) { _ = try decode(data) }
            return nil
        } catch is DecodingError {
            return try StoreFiles.quarantine(paths.settingsFile)
        } catch StoreError.tooLarge {
            return try StoreFiles.quarantine(paths.settingsFile)
        }
    }

    /// Missing keys take their first-launch values, including the download folder.
    private func decode(_ data: Data) throws -> Settings {
        var settings = try MacDMJSON.decoder().decode(Settings.self, from: data)
        let keys = try MacDMJSON.decoder().decode([String: JSONValue].self, from: data)
        if keys["downloadDirectory"] == nil { settings.downloadDirectory = Settings(paths: paths).downloadDirectory }
        return settings
    }

    private func scheduleWrite() {
        guard pendingWrite == nil else { return }
        pendingWrite = Task { [clock] in
            do { try await clock.sleep(for: .milliseconds(500)) } catch { return }
            self.debounceElapsed()
        }
    }

    private func debounceElapsed() {
        guard !Task.isCancelled else { return }
        pendingWrite = nil
        do {
            try writeIfDirty()
        } catch {
            StoreFiles.log.error("Could not write settings.json: \(error, privacy: .private)")
            scheduleWrite()
        }
    }

    private func writeIfDirty() throws {
        guard dirty, let current else { return }
        try StoreFiles.prepareDataDirectory(paths)
        try preserveUnreadableFile()
        try AtomicFile.write(MacDMJSON.encoder(pretty: true).encode(current), to: paths.settingsFile, permissions: 0o600,
                             durability: .drive)
        dirty = false
        pendingWrite?.cancel()
        pendingWrite = nil
    }

    private func preserveUnreadableFile() throws {
        do {
            guard let data = try StoreFiles.read(paths.settingsFile, limit: Self.sizeLimit) else { return }
            _ = try decode(data)
        } catch is DecodingError {
            _ = try StoreFiles.quarantine(paths.settingsFile)
        } catch StoreError.tooLarge {
            _ = try StoreFiles.quarantine(paths.settingsFile)
        }
    }
}
