import AppKit
import Foundation
import MacDMModels
import Testing
@testable import MacDM

/// Time that moves only when a test says so.
@MainActor
final class ManualDesktopClock {
    private(set) var now = Date(timeIntervalSince1970: 1_000_000)
    private var sleepers: [(due: Date, resume: CheckedContinuation<Void, Never>)] = []

    var clock: DesktopClock {
        DesktopClock(now: { self.now }, sleep: { duration in
            await withCheckedContinuation { continuation in
                self.sleepers.append((self.now.addingTimeInterval(duration / .seconds(1)), continuation))
            }
        })
    }

    var sleeperCount: Int { sleepers.count }

    func advance(_ duration: Duration) async {
        await settle()
        now.addTimeInterval(duration / .seconds(1))
        let due = sleepers.filter { $0.due <= now }
        sleepers.removeAll { $0.due <= now }
        for sleeper in due { sleeper.resume.resume() }
        await settle()
    }

    /// Lets tasks that are ready run.
    func settle() async {
        for _ in 0..<50 { await Task.yield() }
    }
}

/// Counts every look at the contents, so that tests can prove there was none.
@MainActor
final class SpyPasteboard: PasteboardReading {
    private(set) var changeCount = 0
    private(set) var declaredTypes: [String] = []
    private(set) var reads = 0
    private(set) var detections = 0
    var readsWithoutAsking = false
    private var contents: String?

    func copy(_ text: String, types: [String] = ["public.utf8-plain-text"]) {
        contents = text
        declaredTypes = types
        changeCount += 1
    }

    /// As the system does: it finds the trackers inside a magnet link, but nothing in one without.
    func detectsWebLink() async -> Bool {
        detections += 1
        return contents.map { $0.contains("http") || $0.contains("&tr=") } ?? false
    }

    func string() -> String? {
        reads += 1
        return contents
    }
}

@MainActor
final class FakeCentre: NotificationCentre {
    var status = NotificationAuthorization.authorized
    var grants = true
    private(set) var requests = 0
    private(set) var posted: [NotificationMessage] = []
    private(set) var removed: [String] = []

    func authorization() async -> NotificationAuthorization { status }
    func requestAuthorization() async -> Bool {
        requests += 1
        status = grants ? .authorized : .denied
        return grants
    }
    func add(_ message: NotificationMessage) async { posted.append(message) }
    func remove(_ identifiers: [String]) { removed += identifiers }
}

@MainActor
final class FakeDockTile: DockTileShowing {
    private(set) var shown: [DockState] = []
    func show(_ state: DockState) { shown.append(state) }
}

@MainActor
final class FakeLoginItem: LoginItemControlling {
    struct Refused: LocalizedError { var errorDescription: String? { "Not in Applications." } }

    var status = LoginItemStatus.notRegistered
    var refuses = false
    var needsApproval = false
    private(set) var registrations = 0
    private(set) var removals = 0

    func register() throws {
        if refuses { throw Refused() }
        registrations += 1
        status = needsApproval ? .requiresApproval : .enabled
    }

    func unregister() throws {
        removals += 1
        status = .notRegistered
    }
}

/// Counts what reaches the queue, which is the only way the app makes a request for a link.
actor SpyQueue: QueueFacade {
    private(set) var submitted: [[JobDraft]] = []
    private(set) var probes = 0
    private(set) var resumed: [Job.ID] = []
    private(set) var removed: [Job.ID] = []
    private(set) var linkUpdates: [LinkUpdate] = []
    /// What the app's fake calls did, in order.
    private(set) var calls: [String] = []
    private var jobs: [Job] = []
    private var linkError: EngineError?

    struct LinkUpdate: Equatable {
        var job: Job.ID
        var url: URL
        var secrets: JobSecrets?
    }

    func hold(_ jobs: [Job]) { self.jobs = jobs }

    // "Extract": the test says what the extraction reports.
    private(set) var extractionsAsked: [Job.ID] = []
    private(set) var extractionFolders: [URL?] = []
    private(set) var extractionsBegun: [Job.ID] = []
    private(set) var extractionsDiscarded: [Job.ID] = []
    private(set) var extractionsStopped = 0
    private(set) var extractionResults: [ExtractionResult?] = []
    private var extraction: AsyncStream<PostEvent>.Continuation?

    func extract(_ id: Job.ID, into folder: URL?) async -> AsyncStream<PostEvent> {
        extractionsAsked.append(id)
        extractionFolders.append(folder)
        let (stream, continuation) = AsyncStream.makeStream(of: PostEvent.self)
        continuation.onTermination = { reason in
            if case .cancelled = reason { Task { await self.noteStopped() } }
        }
        extraction = continuation
        return stream
    }
    private func noteStopped() { extractionsStopped += 1 }
    func tell(_ event: PostEvent) {
        extraction?.yield(event)
        switch event {
        case .done, .failed: extraction?.finish()
        default: break
        }
    }
    func setExtraction(_ id: Job.ID, _ result: ExtractionResult?) async { extractionResults.append(result) }
    func extractionStarted(_ id: Job.ID) async { extractionsBegun.append(id) }
    /// As the engine does: it says that it was cancelled, and ends.
    func stopExtracting(_ id: Job.ID) async {
        extractionsDiscarded.append(id)
        tell(.failed(JobError(code: "cancelled", message: "Extracting was cancelled.")))
    }
    func refuseLinks(with error: EngineError?) { linkError = error }

    // Names and folders: what was asked for, in order. The test says which of them is refused.
    private(set) var fileCommands: [String] = []
    private var fileError: TorrentFilesError?
    func refuseFiles(with error: TorrentFilesError?) { fileError = error }
    private func note(_ command: String) throws {
        fileCommands.append(command)
        if let fileError { throw fileError }
    }
    func rename(_ id: Job.ID, to text: String) async throws { try note("rename \(text)") }
    func relocate(_ id: Job.ID, to folder: String) async throws { try note("move \(jobs.first { $0.id == id }?.name ?? "?") \(folder)") }
    func createFolder(in parent: String, named text: String) async throws -> String {
        try note("new \(parent) \(text)")
        return parent + "/" + text
    }
    func renameFolder(_ path: String, to text: String) async throws -> String {
        try note("rename folder \(path) \(text)")
        return (path as NSString).deletingLastPathComponent + "/" + text
    }

    func events() async -> AsyncStream<QueueEvent> { AsyncStream { $0.finish() } }
    func start() async throws {}
    func shutDown() async {}
    func allJobs() async -> [Job] { jobs }
    func add(_ drafts: [JobDraft]) async -> [Job.ID] { await submit(drafts).compactMap(\.addedID) }
    func submit(_ drafts: [JobDraft]) async -> [AddOutcome] {
        calls.append("submit")
        submitted.append(drafts)
        return drafts.map { _ in .added(Job.ID()) }
    }
    func insert(_ jobs: [Job]) async {}
    func resume(_ ids: [Job.ID]) async {
        calls.append("resume")
        resumed += ids
    }
    func pause(_ ids: [Job.ID]) async {}
    func startNow(_ ids: [Job.ID]) async {}
    func remove(_ ids: [Job.ID], partFile: PartFileDisposition) async {
        calls.append("remove \(partFile)")
        removed += ids
        jobs.removeAll { ids.contains($0.id) }
    }
    func restart(_ ids: [Job.ID]) async {}
    func move(_ ids: [Job.ID], before: Job.ID?) async {}
    func setPriority(_ ids: [Job.ID], _ p: Int) async {}
    func update(_ id: Job.ID, _ change: JobEdit) async {}
    func updateLink(_ id: Job.ID, newURL: URL, secrets: JobSecrets?) async throws {
        calls.append("updateLink")
        linkUpdates.append(LinkUpdate(job: id, url: newURL, secrets: secrets))
        if let linkError { throw linkError }
    }
    func pauseAll() async {}
    func resumeAll() async {}
    func settingsDidChange() async {}
    func probe(_ request: JobRequest) async throws -> ProbeResult {
        probes += 1
        throw EngineError.invalidURL
    }
}

@MainActor
struct DesktopFixture {
    let model: AppModel
    let queue = SpyQueue()
    let system = FakeSystem()
    let time = ManualDesktopClock()
    let pasteboard = SpyPasteboard()
    let centre = FakeCentre()
    let dock = FakeDockTile()
    let login = FakeLoginItem()
    var desktop: DesktopServices { model.desktop! }

    init(_ configure: (inout Settings) -> Void = { _ in }) {
        var settings = Settings()
        settings.downloadDirectory = "/nonexistent/macdm-tests"
        configure(&settings)
        let services = AppServices(queue: queue, settings: SampleSettingsStore(settings), initialSettings: settings)
        model = AppModel(services: services, defaults: nil, system: system)
        model.installDesktop(DesktopDependencies(
            pasteboard: pasteboard, notifications: centre, dockTile: dock, loginItem: login, clock: time.clock))
        desktop.activate = {}
    }

    func job(_ name: String, _ status: JobStatus, id: Job.ID = Job.ID(), total: Int64 = 1_000,
             error: EngineError? = nil, completedAt: Date? = nil) -> Job {
        Job(id: id, name: name, sources: [Source(url: URL(string: "https://files.example.com/\(name)?token=s3cret")!)],
            destinationDirectory: "/nonexistent/macdm-tests",
            finalPath: status == .completed ? "/nonexistent/macdm-tests/\(name)" : nil, totalBytes: total,
            status: status, completedAt: completedAt, lastError: error?.jobError())
    }

    /// The baseline poll: whatever is on the pasteboard before watching starts is left alone.
    func watch() async { await desktop.watcher.poll() }

    func copyAndPoll(_ text: String, types: [String] = ["public.utf8-plain-text"]) async {
        pasteboard.copy(text, types: types)
        await desktop.watcher.poll()
    }

    func posted() async -> [NotificationMessage] {
        await time.settle()
        await desktop.notifications.settle()
        return centre.posted
    }
}
