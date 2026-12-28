import Foundation
import Synchronization
import MacDMModels

/// Verifies, finalises, sorts, extracts, and runs actions (spec/09).
public actor PostProcessor: PostProcessing {
    /// Moves one item to the Trash. The app's `SystemActions` unless a test says otherwise.
    typealias Trash = @Sendable (URL) async throws -> Void

    private let environment: PostEnvironment
    private let trash: Trash
    private let stages: [any PipelineStage]
    private let running = RunningPipelines()
    private let services: PostServices

    public init(environment: PostEnvironment) {
        self.init(environment: environment) { try await environment.system.moveToTrash($0) }
    }

    init(environment: PostEnvironment, stages: [any PipelineStage] = PostPipeline.stages,
         availableSpace: @escaping @Sendable (URL) -> Int64? = ArchiveExtraction.volumeSpace,
         command: PostCommandRunner? = nil,
         rarWatch: ProcessRunner.Watch = .init(),
         trash: @escaping Trash) {
        self.environment = environment
        self.services = PostServices(availableSpace: availableSpace, command: command, rarWatch: rarWatch)
        self.stages = stages
        self.trash = trash
    }

    /// Ends with `.done` or `.failed`. Once the file is in place under its final name the outcome is
    /// always `.done`, even if cancelled, so that the final path is never lost.
    public nonisolated func run(_ job: Job, partPath: String) -> AsyncStream<PostEvent> {
        let (stream, continuation) = AsyncStream.makeStream(of: PostEvent.self)
        let pipeline = PostPipeline(stages: stages)
        let context = PostContext(
            job: job, partPath: partPath, environment: environment, trash: trash, services: services,
            emit: { continuation.yield($0) })
        let coordinator = services.coordinator
        let task = running.start(job.id) {
            await coordinator.forget(job.id)
            await pipeline.run(context)
            continuation.finish()
        }
        continuation.onTermination = { termination in
            if case .cancelled = termination { task.cancel() }
        }
        return stream
    }

    /// Does not wait: a pipeline that is waiting for the owner's answer stops once it is given.
    /// What an extraction had unpacked is kept, as "name (incomplete)".
    public func cancel(_ id: Job.ID) async { running.cancel(id) }

    /// "Stop" on an archive that is being extracted, once the owner has agreed that what was unpacked
    /// so far is removed. Nothing else removes it.
    public func stopExtracting(_ id: Job.ID) async {
        services.discarded.insert(id)
        running.cancel(id)
    }

    /// One archive that has just been extracted, for the notification and the webhook.
    public struct Extraction: Sendable, Equatable {
        public var jobID: Job.ID
        public var setID: String
        public var archiveName: String
        public var folder: URL
    }

    /// An archive that was to be extracted after its download and was not.
    public struct ExtractionFailure: Sendable, Equatable {
        public var jobID: Job.ID
        public var setID: String
        public var archiveName: String
        /// For the owner. Without links or full paths.
        public var message: String
    }

    /// Every automatic extraction that fails from now on. The answer to "Extract" is in its own events.
    public nonisolated func extractionFailures() -> AsyncStream<ExtractionFailure> { services.extractionFailures.stream() }

    /// Whether the 7-Zip at `path` can decompress RAR, which copies from elsewhere often cannot.
    public static func unpacksRar(sevenZip path: String) async -> Bool {
        await SevenZipCapability.shared.unpacksRar(Extractor(kind: .sevenZip, path: path, clock: ContinuousClock()))
    }

    /// Every extraction from now on.
    public nonisolated func extractions() -> AsyncStream<Extraction> { services.extractions.stream() }

    /// "Extract" on a completed archive, whatever `autoExtract` says. The job's status does not change.
    /// Ends with `.done`, the job carrying any warnings, or with `.failed` saying why nothing was made.
    /// `folder`: where the extracted folder is made, when not beside the archive.
    public nonisolated func extract(_ job: Job, into folder: URL? = nil) -> AsyncStream<PostEvent> {
        let (stream, continuation) = AsyncStream.makeStream(of: PostEvent.self)
        let initial = PostContext(
            job: job, partPath: "", environment: environment, trash: trash, services: services,
            emit: { continuation.yield($0) })
        services.discarded.remove(job.id)
        let task = running.start(job.id) {
            defer { continuation.finish() }
            var context = initial
            guard let path = context.job.finalPath,
                  let source = ArchiveSource.locate(URL(filePath: path, directoryHint: .notDirectory)),
                  FileManager.default.fileExists(atPath: path) else {
                continuation.yield(.failed(JobError(code: "notAnArchive", message: "There is no archive to extract.")))
                return
            }
            let setID = ExtractStage.setID(context.job, source)
            let services = context.services
            guard await services.coordinator.claim(setID, again: source) else {
                continuation.yield(.failed(JobError(code: "alreadyExtracting", message: "This archive is being extracted.")))
                return
            }
            // Finding out what is in it is part of the checking.
            continuation.yield(.stage(.checkingArchive))
            do {
                var extraction = services.extraction(context)
                extraction.destination = folder
                let outcome = try await extraction.run(source, key: setID, testOnly: false) { continuation.yield($0) }
                if case .extracted(let folder, _, let warnings, _) = outcome {
                    await services.coordinator.release(setID, extracted: true)
                    warnings.forEach { context.warn($0) }
                    context.job.extraction = ExtractionResult(folder: folder, warnings: warnings)
                    if let problem = try await services.announceExtraction(
                        context, archive: source.first.lastPathComponent, folder: folder) {
                        context.warn(problem)
                        context.job.extraction?.add(problem)
                    }
                    services.extractions.send(Extraction(
                        jobID: context.job.id, setID: setID, archiveName: source.first.lastPathComponent, folder: folder))
                    continuation.yield(.done(context.job))
                } else {
                    await services.coordinator.release(setID, extracted: false)
                    continuation.yield(.failed(JobError(
                        code: "extractionFailed",
                        message: ExtractStage.message(outcome, name: source.first.lastPathComponent))))
                }
            } catch {
                await services.coordinator.release(setID, extracted: false)
                continuation.yield(.failed(JobError(code: "cancelled", message: "Extracting was cancelled.")))
            }
        }
        continuation.onTermination = { termination in
            if case .cancelled = termination { task.cancel() }
        }
        return stream
    }

    /// "Test" buttons in settings. The first returns the command's output.
    public func testCommand(_ command: PostCommand) async throws -> String {
        try await actions.testCommand(command)
    }

    public func testWebhook() async throws { try await actions.testWebhook() }

    /// The command and webhook for what happens outside the pipeline.
    public nonisolated var actions: PostActions {
        let settings = environment.settings
        return PostActions(settings: { settings() }, secrets: environment.secrets, clock: environment.clock,
                           command: services.command ?? PostCommandRunner(clock: environment.clock))
    }
}

public struct PostEnvironment: Sendable {
    public var paths: AppPaths
    public var settings: @Sendable () -> Settings
    public var resumeStore: any ResumeStoring
    public var secrets: any SecretStoring
    /// The whole list, to find the other members of an archive set.
    public var allJobs: @Sendable () async -> [Job]
    public var system: any SystemActions
    public var prompt: any OwnerPrompting
    public var tools: any ToolLocating
    public var clock: any Clock<Duration>
    /// The date, for ages measured against the dates stored in jobs.
    public var now: @Sendable () -> Date = { .now }

    public init(paths: AppPaths, settings: @escaping @Sendable () -> Settings, resumeStore: any ResumeStoring,
                secrets: any SecretStoring, allJobs: @escaping @Sendable () async -> [Job], system: any SystemActions,
                prompt: any OwnerPrompting, tools: any ToolLocating, clock: any Clock<Duration> = ContinuousClock()) {
        self.paths = paths
        self.settings = settings
        self.resumeStore = resumeStore
        self.secrets = secrets
        self.allJobs = allJobs
        self.system = system
        self.prompt = prompt
        self.tools = tools
        self.clock = clock
    }
}

/// What the stages of one processor share.
struct PostServices: Sendable {
    let coordinator = ExtractionCoordinator()
    let extractions = Broadcast<PostProcessor.Extraction>()
    let extractionFailures = Broadcast<PostProcessor.ExtractionFailure>()
    let discarded = DiscardedExtractions()
    var availableSpace: @Sendable (URL) -> Int64?
    /// Set by tests, which must not run a shell with the owner's environment.
    var command: PostCommandRunner?
    var rarWatch = ProcessRunner.Watch()

    func actions(_ context: PostContext) -> PostActions {
        let settings = context.settings
        return PostActions(settings: { settings }, secrets: context.environment.secrets, clock: context.environment.clock,
                           command: command ?? PostCommandRunner(clock: context.environment.clock))
    }

    /// The `archive.extracted` webhook. Returns a warning when it was not accepted.
    func announceExtraction(_ context: PostContext, archive: String, folder: URL) async throws -> String? {
        guard PostActions.wantsWebhook(context.settings, context.job) else { return nil }
        let path = folder.path(percentEncoded: false).trimmingSuffix("/")
        return try await actions(context).post(.make("archive.extracted", job: context.job, path: path, name: archive))
    }

    func extraction(_ context: PostContext) -> ArchiveExtraction {
        let id = context.job.id, discarded = discarded
        return ArchiveExtraction(environment: context.environment, trash: context.trash, availableSpace: availableSpace,
                                 rarWatch: rarWatch, discardsWhenStopped: { discarded.contains(id) })
    }
}

/// The archives whose owner said, with "Stop", that what was unpacked so far may be removed.
final class DiscardedExtractions: Sendable {
    private let ids = Mutex<Set<Job.ID>>([])

    func insert(_ id: Job.ID) { ids.withLock { _ = $0.insert(id) } }
    func remove(_ id: Job.ID) { ids.withLock { _ = $0.remove(id) } }
    func contains(_ id: Job.ID) -> Bool { ids.withLock { $0.contains(id) } }
}
