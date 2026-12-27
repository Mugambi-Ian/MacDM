import Foundation
import MacDMModels

/// Stage 1, spec/09 section 2. A mismatch leaves the part file under its `.macdmpart` name; "Keep
/// Anyway" runs the pipeline again on a job without the expected hash.
struct ChecksumStage: PipelineStage {
    let stage = PostStage.verifying

    func isNeeded(_ context: PostContext) -> Bool {
        context.settings.verifyChecksums && context.job.expectedSHA256 != nil && context.job.kind != .torrent
    }

    func run(_ context: inout PostContext) async throws {
        let part = URL(filePath: context.partPath, directoryHint: .notDirectory)
        guard FileManager.default.fileExists(atPath: context.partPath) else {
            throw JobError(code: "partFileMissing", message: "The downloaded data is missing.")
        }
        let emit = context.emit
        let actual = try await Checksum.sha256(of: part) { emit(.fraction($0)) }
        // A stored value that is not a SHA-256 can match nothing, and is not quietly skipped.
        guard context.job.expectedSHA256.flatMap(Checksum.normalise) == actual else {
            throw ChecksumMismatch(
                error: JobError(code: "checksumMismatch", message: "The file does not match the SHA-256 you provided."),
                actual: actual)
        }
        context.job.verification = .passed
    }
}
