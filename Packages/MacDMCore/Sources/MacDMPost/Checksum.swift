import CryptoKit
import Foundation
import MacDMModels

/// SHA-256 of files the owner supplied a hash for (spec/09 section 2). SHA-256 is the only algorithm
/// the specification lists, and the expected value only ever comes from the owner or from their own
/// HyperDM list: checksum files found next to a download are never read, since they come from the
/// same place as the file and would prove nothing.
public enum Checksum {
    static let chunkSize = 1 << 20

    /// Whether a hash given with a download will be checked. The Add sheet offers its SHA-256 field
    /// only then.
    public static func isActive(_ settings: Settings) -> Bool { settings.verifyChecksums }

    /// 64 lowercase hex digits, or nil when the text is not a SHA-256. White space around it is
    /// ignored, as is anything a copied `shasum` line has after the hash.
    public static func normalise(_ text: String) -> String? {
        guard text.utf8.count <= 4_096,
              let first = text.split(whereSeparator: \.isWhitespace).first?.lowercased(),
              first.utf8.count == 64, first.utf8.allSatisfy({ Array("0123456789abcdef".utf8).contains($0) })
        else { return nil }
        return first
    }

    /// Lowercase hex SHA-256 of a file, read in 1 MiB steps on a utility-priority task. `progress`
    /// receives 0...1. Only regular files are read, so a pipe or device cannot hold it up.
    public static func sha256(of file: URL, progress: @Sendable (Double) -> Void = { _ in }) async throws -> String {
        try await withoutActuallyEscaping(progress) { progress in
            let task = Task.detached(priority: .utility) { try hash(file, progress: progress) }
            return try await withTaskCancellationHandler {
                try await task.value
            } onCancel: {
                task.cancel()
            }
        }
    }

    private static func hash(_ file: URL, progress: (Double) -> Void) throws -> String {
        let descriptor = open(file.path(percentEncoded: false), O_RDONLY | O_NONBLOCK | O_CLOEXEC)
        guard descriptor >= 0 else { throw JobError(code: "readFailed", message: "The file could not be opened.", detail: "errno \(errno)") }
        defer { close(descriptor) }
        var info = stat()
        guard fstat(descriptor, &info) == 0, info.st_mode & S_IFMT == S_IFREG else {
            throw JobError(code: "readFailed", message: "Only files can be verified.")
        }
        var hasher = SHA256()
        var buffer = [UInt8](repeating: 0, count: chunkSize)
        var done: Int64 = 0
        var reported = 0.0
        while true {
            try Task.checkCancellation()
            let count = buffer.withUnsafeMutableBytes { read(descriptor, $0.baseAddress, $0.count) }
            if count == 0 { break }
            guard count > 0 else {
                if errno == EINTR { continue }
                throw JobError(code: "readFailed", message: "The file could not be read.", detail: "errno \(errno)")
            }
            buffer.withUnsafeBytes { hasher.update(bufferPointer: UnsafeRawBufferPointer(rebasing: $0[0..<count])) }
            done += Int64(count)
            let fraction = info.st_size > 0 ? min(Double(done) / Double(info.st_size), 1) : 1
            // At most a hundred reports, however large the file.
            if fraction - reported >= 0.01 || fraction == 1 {
                reported = fraction
                progress(fraction)
            }
        }
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }
}
