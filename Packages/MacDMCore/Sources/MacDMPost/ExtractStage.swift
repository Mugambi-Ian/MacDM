import Foundation
import MacDMModels

/// Stage 4, spec/09 section 5. Nothing here fails the job: the download itself is complete and in
/// place, so problems with the archive become warnings on it.
struct ExtractStage: PipelineStage {
    let stage = PostStage.extracting

    /// A set added a file at a time is not judged until it has stopped growing.
    static let debounce: TimeInterval = 10

    func isNeeded(_ context: PostContext) -> Bool {
        guard let path = context.job.finalPath, ArchiveSource.isArchive((path as NSString).lastPathComponent) else {
            return false
        }
        return Self.wantsExtraction(context) || Self.wantsTestOnly(context)
    }

    private static func wantsExtraction(_ context: PostContext) -> Bool {
        context.job.postActions?.autoExtract ?? context.settings.autoExtract
    }

    /// A download that another program began, without a hash, is verified by the integrity test (spec/03 section 5.6).
    private static func wantsTestOnly(_ context: PostContext) -> Bool {
        context.job.origin.isAdopted && context.job.expectedSHA256 == nil
    }

    func run(_ context: inout PostContext) async throws {
        guard let path = context.job.finalPath else { return }
        let file = URL(filePath: path, directoryHint: .notDirectory)
        let coordinator = context.services.coordinator
        await coordinator.finalised(context.job.id)
        guard var source = ArchiveSource.locate(file) else { return }

        let setID = Self.setID(context.job, source)
        if source.style != nil || context.job.archiveSetID != nil {
            guard try await isReady(context, setID: setID) else { return }
            // Looked at again now that the other members have their names.
            source = ArchiveSource.locate(file) ?? source
        }
        guard await coordinator.claim(setID, source) else { return }
        let testOnly = !Self.wantsExtraction(context)
        let emit = context.emit
        let outcome: ArchiveExtraction.Outcome
        do {
            outcome = try await context.services.extraction(context).run(
                source, key: setID, testOnly: testOnly) { emit(.fraction($0)) }
        } catch {
            await coordinator.release(setID, extracted: false)
            throw error
        }
        var done = false
        if case .extracted = outcome { done = true }
        await coordinator.release(setID, extracted: done)
        Self.record(outcome, source, setID: setID, in: &context)
        if !testOnly { Self.noteResult(outcome, source, setID: setID, in: &context) }
        if case .extracted(let folder, _, _, _) = outcome,
           let problem = try await context.services.announceExtraction(
               context, archive: source.first.lastPathComponent, folder: folder) {
            context.warn(problem)
            context.job.extraction?.add(problem)
        }
    }

    static func setID(_ job: Job, _ source: ArchiveSource) -> String {
        if let id = job.archiveSetID { return id }
        let name = source.first.lastPathComponent
        if let style = source.style, let member = ArchiveSet.identify(fileName: name) {
            return ArchiveSet.setID(directory: job.destinationDirectory, base: member.base, style: style)
        }
        return ArchiveSet.setID(directory: job.destinationDirectory, base: name, style: .genericSplit)
    }

    /// Every other download of the set has its file, after waiting out a batch that is being added.
    private func isReady(_ context: PostContext, setID: String) async throws -> Bool {
        for _ in 0..<6 {
            let others = await context.environment.allJobs().filter {
                $0.id != context.job.id && $0.archiveSetID == setID
            }
            let newest = (others.map(\.createdAt) + [context.job.createdAt]).max() ?? context.job.createdAt
            let age = context.environment.now().timeIntervalSince(newest)
            if age >= 0, age < Self.debounce {
                try await context.environment.clock.sleep(for: .seconds(Self.debounce - age))
                // A test's clock moves without the wall clock, so one wait is enough.
                if context.environment.now().timeIntervalSince(newest) < Self.debounce { return await done(context, setID: setID) }
                continue
            }
            return await done(context, setID: setID)
        }
        return false
    }

    private func done(_ context: PostContext, setID: String) async -> Bool {
        for other in await context.environment.allJobs()
        where other.id != context.job.id && other.archiveSetID == setID && other.status != .completed {
            guard other.status == .processing, await context.services.coordinator.isFinalised(other.id) else {
                return false
            }
        }
        return true
    }

    private static func record(
        _ outcome: ArchiveExtraction.Outcome, _ source: ArchiveSource, setID: String, in context: inout PostContext
    ) {
        let name = source.first.lastPathComponent
        let isAdopted = context.job.expectedSHA256 == nil && context.job.origin.isAdopted
        switch outcome.cause {
        case .extracted(let folder, let trashed, let warnings, let verified):
            if isAdopted, verified { context.job.verification = .passed }
            context.extractedFolder = folder
            warnings.forEach { context.warn($0) }
            if trashed > 0 {
                context.warn("Extracted to “\(folder.lastPathComponent)”; the archive was moved to the Trash.")
            }
            context.services.extractions.send(PostProcessor.Extraction(
                jobID: context.job.id, setID: setID, archiveName: name, folder: folder))
        case .tested(verified: true):
            context.job.verification = .passed
        case .damaged:
            if isAdopted { context.job.verification = .failed(actual: "") }
            context.warn(message(outcome, name: name))
        default:
            context.warn(message(outcome, name: name))
        }
    }

    /// For the row and the notification: a warning in the details is easily missed.
    private static func noteResult(
        _ outcome: ArchiveExtraction.Outcome, _ source: ArchiveSource, setID: String, in context: inout PostContext
    ) {
        switch outcome {
        case .extracted(let folder, _, let warnings, _):
            context.job.extraction = ExtractionResult(folder: folder, warnings: warnings)
        case .tested: context.job.extraction = nil
        default:
            let name = source.first.lastPathComponent
            let problem = message(outcome, name: name)
            context.job.extraction = ExtractionResult(problem: problem)
            context.services.extractionFailures.send(PostProcessor.ExtractionFailure(
                jobID: context.job.id, setID: setID, archiveName: name, message: problem))
        }
    }

    /// What the owner is told when an archive was not extracted.
    static func message(_ outcome: ArchiveExtraction.Outcome, name: String) -> String {
        switch outcome {
        case .missingPart(let number): "“\(name)” is incomplete: missing part \(number)."
        case .needsRarSevenZip(.password): """
            “\(name)” is protected with a password and was not extracted. MacDM’s own 7-Zip is missing, and the one \
            installed on this Mac cannot unpack RAR. Install MacDM again to get it back.
            """
        case .needsRarSevenZip(.method): """
            “\(name)” was not extracted. It uses a RAR feature that macOS cannot unpack. MacDM’s own 7-Zip is \
            missing, and the one installed on this Mac cannot unpack RAR. Install MacDM again to get it back.
            """
        case .unconfirmed: """
            “\(name)” could not be unpacked correctly. It is damaged, or macOS cannot read \
            it. MacDM’s own 7-Zip, which could tell, is missing. Install MacDM again to get it back.
            """
        case .kept(let folder, let reason):
            message(reason, name: name) + " What was unpacked is in “\(folder.lastPathComponent)”; MacDM removes nothing."

        case .noExtractor: "MacDM’s own 7-Zip is missing, so “\(name)” was not extracted. Install MacDM again to get it back."
        case .hostile: "Archive tried to write outside its folder, so “\(name)” was not extracted."
        case .damaged: "“\(name)” is damaged and was not extracted."
        case .passwordNeeded: "“\(name)” needs a password and was not extracted."
        case .diskFull(let error): "“\(name)” was not extracted. \(error.message)"
        case .failed(let reason): "“\(name)” was not extracted. \(reason)"
        case .tested(verified: false): "The checksums in “\(name)” could not be confirmed, only the sizes."
        case .extracted, .tested: ""
        }
    }
}

extension ExtractionResult {
    init(folder: URL, warnings: [String]) {
        self.init(folder: folder.path(percentEncoded: false), problem: warnings.isEmpty ? nil : warnings.joined(separator: " "))
    }

    mutating func add(_ more: String) { problem = problem.map { $0 + " " + more } ?? more }
}
