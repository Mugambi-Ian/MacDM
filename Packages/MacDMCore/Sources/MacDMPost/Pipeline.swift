import Foundation
import MacDMModels
import Synchronization

/// One step of the pipeline (spec/09 section 1). Each stage is a type in its own file.
protocol PipelineStage: Sendable {
    /// Reported to the owner when the stage runs.
    var stage: PostStage { get }
    /// False: the stage is skipped and nothing is reported.
    func isNeeded(_ context: PostContext) -> Bool
    /// A thrown error stops the pipeline.
    func run(_ context: inout PostContext) async throws
}

/// Thrown by a stage that computed a hash other than the expected one.
struct ChecksumMismatch: Error {
    var error: JobError
    /// Lowercase hex.
    var actual: String
}

/// What the stages share, and hand on to one another.
struct PostContext: Sendable {
    var job: Job
    let partPath: String
    let environment: PostEnvironment
    /// Read once, so that a change in settings cannot split one run.
    let settings: Settings
    let trash: PostProcessor.Trash
    let services: PostServices
    /// Where the extract stage put the archive's contents.
    var extractedFolder: URL?
    let emit: @Sendable (PostEvent) -> Void
    /// Where the finalise stage puts the file. The sort stage may change it.
    var targetDirectory: URL
    /// True once the part file is gone (renamed or discarded): there is no going back.
    var isFinalised = false

    init(job: Job, partPath: String, environment: PostEnvironment, trash: @escaping PostProcessor.Trash,
         services: PostServices, emit: @escaping @Sendable (PostEvent) -> Void) {
        self.services = services
        self.job = job
        self.partPath = partPath
        self.environment = environment
        self.settings = environment.settings()
        self.trash = trash
        self.emit = emit
        self.targetDirectory = URL(filePath: job.destinationDirectory, directoryHint: .isDirectory)
    }

    mutating func warn(_ message: String) {
        job.warnings.append(message)
        emit(.warning(message))
    }
}

struct PostPipeline: Sendable {
    /// In execution order. Sorting (stage 3 of the spec) comes before finalising (stage 2) because
    /// it only chooses the folder, so that the rename puts the file straight into it.
    static let stages: [any PipelineStage] = [
        ChecksumStage(),
        SortStage(),
        FinaliseStage(),
        ExtractStage(),
        ActionsStage(),
        AfterAllStage(),
    ]

    let stages: [any PipelineStage]

    func run(_ initial: PostContext) async {
        var context = initial
        do {
            for stage in stages where stage.isNeeded(context) {
                try Task.checkCancellation()
                context.emit(.stage(stage.stage))
                try await stage.run(&context)
            }
        } catch is CancellationError {
            guard context.isFinalised else {
                context.emit(.failed(JobError(code: "cancelled", message: "Finishing the download was cancelled.")))
                return
            }
            context.warn("Cancelled after the file was saved.")
        } catch let error as JobError {
            context.emit(.failed(error))
            return
        } catch let mismatch as ChecksumMismatch {
            context.emit(.failed(mismatch.error, actualSHA256: mismatch.actual))
            return
        } catch {
            context.emit(.failed(JobError(
                code: "postProcessingFailed", message: "The download could not be finished.",
                detail: Self.describe(error))))
            return
        }
        context.emit(.done(context.job))
    }

    /// Domain and code only: an error's text may quote a URL or a path.
    static func describe(_ error: any Error) -> String {
        let error = error as NSError
        return "\(error.domain) \(error.code)"
    }
}

/// The tasks in flight, by job, so that `cancel` can reach them.
final class RunningPipelines: Sendable {
    private let tasks = Mutex<[Job.ID: [UUID: Task<Void, Never>]]>([:])

    func start(_ id: Job.ID, _ work: @escaping @Sendable () async -> Void) -> Task<Void, Never> {
        let token = UUID()
        // The task's own removal takes the lock too, so it cannot run before the insertion.
        return tasks.withLock { tasks in
            let task = Task {
                await work()
                self.remove(id, token)
            }
            tasks[id, default: [:]][token] = task
            return task
        }
    }

    func cancel(_ id: Job.ID) {
        let found = tasks.withLock { $0[id]?.values.map { $0 } ?? [] }
        for task in found { task.cancel() }
    }

    private func remove(_ id: Job.ID, _ token: UUID) {
        tasks.withLock { tasks in
            tasks[id]?[token] = nil
            if tasks[id]?.isEmpty == true { tasks[id] = nil }
        }
    }
}
