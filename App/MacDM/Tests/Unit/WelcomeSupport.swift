import Foundation
import MacDMImport
import MacDMModels
import Synchronization
import Testing
@testable import MacDM

final class FakeBrowserImporter: BrowserImporting {
    struct State {
        var scan = BrowserScan(profiles: [])
        var summary = BrowserImportSummary()
        var fails = false
        /// Waits here until it is cancelled.
        var hangs = false
        var progress: [BrowserImportProgress] = []
        var scans = 0
        /// Cancelled while it waited.
        var stopped = 0
        /// After it was stopped, it is busy taking back what it made for as long as this is set.
        var holds = false
        var imported: [BrowserImportSelection] = []
    }
    struct Failure: Error {}

    private let state = Mutex(State())
    subscript<Value: Sendable>(_ keyPath: WritableKeyPath<State, Value> & Sendable) -> Value {
        get { state.withLock { $0[keyPath: keyPath] } }
        set { state.withLock { $0[keyPath: keyPath] = newValue } }
    }

    private func pass(_ progress: @Sendable (BrowserImportProgress) -> Void) async throws {
        for step in self[\.progress] { progress(step) }
        if self[\.hangs] {
            do { try await Task.sleep(for: .seconds(3_600)) } catch {
                self[\.stopped] += 1
                while self[\.holds] { await Task.yield() }
                throw error
            }
        }
        if self[\.fails] { throw Failure() }
    }
    func scan(progress: @escaping @Sendable (BrowserImportProgress) -> Void) async throws -> BrowserScan {
        self[\.scans] += 1
        try await pass(progress)
        return self[\.scan]
    }
    func importDownloads(_ selection: BrowserImportSelection,
                         progress: @escaping @Sendable (BrowserImportProgress) -> Void) async throws -> BrowserImportSummary {
        self[\.imported].append(selection)
        try await pass(progress)
        return self[\.summary]
    }
}

final class FakeExtensions: ExtensionFinding {
    private let state = Mutex<(profiles: [BrowserProfile], states: [BrowserProfile.ID: ExtensionDetector.State])>(([], [:]))
    init(_ profiles: [BrowserProfile] = []) { state.withLock { $0.profiles = profiles } }
    func set(_ profile: BrowserProfile, _ value: ExtensionDetector.State) { state.withLock { $0.states[profile.id] = value } }
    func profiles() async -> [BrowserProfile] { state.withLock { $0.profiles } }
    func state(of profile: BrowserProfile) async -> ExtensionDetector.State { state.withLock { $0.states[profile.id] ?? .notFound } }
}

enum BrowserSamples {
    static let personal = BrowserProfile(browser: .chrome, directoryName: "Default", name: "Personal")
    static let work = BrowserProfile(browser: .chrome, directoryName: "Profile 1", name: "Work")
    static let arc = BrowserProfile(browser: .arc, directoryName: "Default", name: "Default")
    static let edge = BrowserProfile(browser: .edge, directoryName: "Default", name: "Profile 1")

    static let scan = BrowserScan(profiles: [
        .init(profile: personal, counts: [.finished: 1_204, .unfinished: 6, .cancelled: 11, .missingFile: 312], continuable: 2,
              leftOut: [.dangerous: 3, .unsupportedLink: 48, .alreadyInMacDM: 9]),
        .init(profile: work, counts: [.finished: 37], leftOut: [.repeated: 2]),
        .init(profile: arc, leftOut: [.unsupportedLink: 4]),
        .init(profile: edge, problem: .busy),
    ], withoutProfiles: [.vivaldi])

    static let summary = BrowserImportSummary(
        imported: [.finished: 1_241, .unfinished: 6, .cancelled: 11], continued: 2, continuedBytes: 3_400_000_000,
        notContinued: ["The server gave the browser no way to confirm the file is unchanged": 1],
        leftOut: [.dangerous: 3, .unsupportedLink: 48, .alreadyInMacDM: 9, .repeated: 2],
        failures: [.init(profile: edge, problem: .busy)])
}

final class FakeOtherApps: OtherAppImporting {
    struct State {
        var scan = OtherAppScan()
        var summary = OtherAppImportSummary()
        var fails = false
        /// Waits here until it is cancelled.
        var hangs = false
        var progress: [OtherAppProgress] = []
        /// Stopping comes too late: it waits until it is cancelled and imports all the same.
        var isLate = false
        var stopped = 0
        /// After it was stopped, it is busy taking back what it made for as long as this is set.
        var holds = false
        var tidied = 0
        var imported: [Set<OtherApp>] = []
    }
    struct Failure: Error {}

    private let state = Mutex(State())
    subscript<Value: Sendable>(_ keyPath: WritableKeyPath<State, Value> & Sendable) -> Value {
        get { state.withLock { $0[keyPath: keyPath] } }
        set { state.withLock { $0[keyPath: keyPath] = newValue } }
    }

    private func pass(_ progress: @Sendable (OtherAppProgress) -> Void) async throws {
        for step in self[\.progress] { progress(step) }
        if self[\.hangs] {
            do { try await Task.sleep(for: .seconds(3_600)) } catch {
                self[\.stopped] += 1
                while self[\.holds] { await Task.yield() }
                self[\.tidied] += 1
                throw error
            }
        }
        if self[\.fails] { throw Failure() }
    }

    func scan(progress: @escaping @Sendable (OtherAppProgress) -> Void) async throws -> OtherAppScan {
        try await pass(progress)
        return self[\.scan]
    }
    func importDownloads(from apps: Set<OtherApp>, progress: @escaping @Sendable (OtherAppProgress) -> Void) async throws -> OtherAppImportSummary {
        self[\.imported].append(apps)
        if self[\.isLate] { try? await Task.sleep(for: .seconds(3_600)) }
        try await pass(progress)
        return self[\.summary]
    }
}

enum OtherAppSamples {
    static let scan = OtherAppScan(apps: [
        .init(app: .transmission, counts: [.finishedTorrent: 1_204, .unfinishedTorrent: 6], leftOut: [.alreadyInMacDM: 9, .noTorrent: 1]),
        .init(app: .qBittorrent, counts: [.finishedTorrent: 48, .unfinishedTorrent: 3]),
        .init(app: .deluge, leftOut: [.alreadyInMacDM: 4]),
        .init(app: .aria2, problem: .noSession),
        .init(app: .motrix, counts: [.finished: 2, .unfinished: 11, .unfinishedTorrent: 1], leftOut: [.unsupportedLink: 2]),
    ])

    static let summary = OtherAppImportSummary(
        imported: [.finished: 2, .unfinished: 11, .finishedTorrent: 1_250, .unfinishedTorrent: 8], continued: 6,
        notContinued: ["This disk cannot clone files, and MacDM does not make full copies of torrents": 1],
        leftOut: [.alreadyInMacDM: 9, .repeated: 2, .unsupportedLink: 2, .noTorrent: 1], failures: [.aria2: .noSession])
}
