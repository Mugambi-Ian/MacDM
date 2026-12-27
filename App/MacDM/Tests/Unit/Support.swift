import Foundation
import MacDMModels
import Testing
@testable import MacDM

typealias Category = MacDMModels.Category
typealias Settings = MacDMModels.Settings

/// Records what the model asks of the system instead of doing it.
@MainActor
final class FakeSystem: SystemActing {
    var opened: [URL] = []
    var revealed: [URL] = []
    var copied: String?
    var pasteboard: String?
    var recycled: [URL] = []
    var refusesToRecycle: Set<URL> = []
    /// Files that are no longer there. The samples' files never were, and count as there.
    var gone: Set<String> = []
    func missing(_ paths: [String]) async -> Set<String> { gone.intersection(paths) }

    /// What the owner picks in the next panels.
    var choices: [URL] = []
    var asked: [FileChoice] = []
    var output: URL?

    func choose(_ choice: FileChoice) async -> URL? {
        asked.append(choice)
        return choices.isEmpty ? nil : choices.removeFirst()
    }
    func chooseOutput(_ name: String) async -> URL? { output }

    func open(_ url: URL) { opened.append(url) }
    func reveal(_ urls: [URL]) { revealed += urls }
    func copy(_ text: String) { copied = text }
    func copyConcealed(_ text: String) { concealed = text }

    var concealed: String?
    var launched: [String] = []
    /// What the next launch answers.
    var opensApplications = true
    var safariSettingsShown = 0
    func openApplication(_ bundleIdentifier: String, arguments: [String]) async -> Bool {
        launched.append(([bundleIdentifier] + arguments).joined(separator: " "))
        return opensApplications
    }
    func openSafariExtensionSettings() async -> Bool {
        safariSettingsShown += 1
        return opensApplications
    }

    func pasteboardText() -> String? { pasteboard }
    func recycle(_ urls: [URL]) async -> [URL] {
        recycled += urls.filter { !refusesToRecycle.contains($0) }
        return urls.filter { refusesToRecycle.contains($0) }
    }
}

@MainActor
final class ManualNow {
    var instant = ContinuousClock().now
    func advance(_ duration: Duration) { instant += duration }
}

@MainActor
struct Fixture {
    let model: AppModel
    let queue: SampleQueue
    let system = FakeSystem()
    let time = ManualNow()

    init(maxRunning: Int = 3) {
        var settings = Settings()
        settings.downloadDirectory = "/nonexistent/macdm-tests"
        settings.maxRunningJobs = maxRunning
        let store = SampleSettingsStore(settings)
        queue = SampleQueue(settings: store, simulates: false)
        let services = AppServices(queue: queue, settings: store, sample: queue)
        let time = time
        model = AppModel(services: services, defaults: nil, system: system, now: { time.instant })
    }

    func job(_ name: String, _ status: JobStatus = .completed, index: Int = 1, priority: Int = 0,
             total: Int64? = 1_000, host: String = "files.example.com") -> Job {
        Job(name: name, sources: [Source(url: URL(string: "https://\(host)/\(name)")!)],
            destinationDirectory: "/nonexistent/macdm-tests",
            finalPath: status == .completed ? "/nonexistent/macdm-tests/\(name)" : nil,
            totalBytes: total, status: status, priority: priority, queueIndex: index,
            createdAt: Date(timeIntervalSince1970: Double(index)))
    }

    /// Feeds events straight into the model, without the queue.
    func show(_ jobs: [Job]) {
        for job in jobs { model.handle(.jobChanged(job)) }
        model.rebuild()
    }

    var names: [String] { model.visible.map(\.row.job.name) }

    /// Waits for work that goes through the queue and back.
    func eventually(_ condition: () -> Bool, sourceLocation: SourceLocation = #_sourceLocation) async {
        for _ in 0..<500 {
            if condition() { return }
            try? await Task.sleep(for: .milliseconds(10))
        }
        Issue.record("Condition not met in time", sourceLocation: sourceLocation)
    }
}
