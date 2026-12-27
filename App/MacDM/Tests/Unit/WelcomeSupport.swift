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
