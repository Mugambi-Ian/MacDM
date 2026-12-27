import Foundation
import MacDMModels
import Synchronization

/// Whether a copy of 7-Zip can decompress RAR. Some distributors, Homebrew among them, leave that
/// code out for licence reasons: such a copy lists every RAR and unpacks only what was stored in it
/// without compression.
actor SevenZipCapability {
    static let shared = SevenZipCapability()
    static let timeout = Duration.seconds(20)

    /// By path, size and date, so that a copy that was replaced is asked again.
    private var known: [String: Bool] = [:]

    /// A tool that gives no answer counts as unable, and is asked again the next time.
    func unpacksRar(_ extractor: Extractor) async -> Bool {
        var info = stat()
        guard stat(extractor.path, &info) == 0 else { return false }
        let key = "\(extractor.path):\(info.st_ino):\(info.st_size):\(info.st_mtimespec.tv_sec).\(info.st_mtimespec.tv_nsec)"
        if let answer = known[key] { return answer }
        guard let result = try? await extractor.run(
            extractor.path, ["i"], password: "", directory: "/", dataOnly: true, timeout: Self.timeout),
            result.status == 0, !result.timedOut, !result.truncated else { return false }
        let answer = Self.listsRarCodecs(result.text)
        known[key] = answer
        return answer
    }

    /// The formats `Rar` and `Rar5` are listed by every copy; the decoders `Rar3` and `Rar5`, with
    /// the method numbers 40303 and 40305, only by one that can use them.
    static func listsRarCodecs(_ text: String) -> Bool {
        var isInCodecs = false
        var found: Set<Substring> = []
        for line in text.split(whereSeparator: \.isNewline) {
            if line.first?.isWhitespace == false {
                isInCodecs = line.hasPrefix("Codecs:")
            } else if isInCodecs {
                found.formUnion(line.split(separator: " ").filter { $0 == "40303" || $0 == "40305" })
            }
        }
        return found.count == 2
    }
}

/// Who unpacks a RAR that a 7-Zip without RAR decompression has listed.
enum RarPlan: Equatable {
    /// Nothing in it is compressed, so 7-Zip can after all. It would leave out links, though.
    case sevenZip
    case bsdtar
    case needsRarSevenZip(ExtractorFailure.RarNeed)

    init(_ entries: [ArchiveEntry]) {
        let files = entries.filter { !$0.isFolder && !$0.isSymbolicLink && $0.hardLinkTarget == nil && $0.size > 0 }
        let isEncrypted = entries.contains(where: \.isEncrypted)
        if files.allSatisfy(\.isStored), isEncrypted || !entries.contains(where: \.isSymbolicLink) {
            self = .sevenZip
        } else if isEncrypted {
            self = .needsRarSevenZip(.password)
        } else if entries.contains(where: \.isFileCopy) {
            // bsdtar would leave an empty file.
            self = .needsRarSevenZip(.method)
        } else {
            self = .bsdtar
        }
    }
}

/// Unpacking RAR with `bsdtar`. It is given all volumes joined on standard input, since it does not
/// look for the later ones itself. It can end without an error and leave wrong data, so its word
/// counts for nothing: `RarVerification` decides.
extension Extractor {
    static let bsdtarPath = "/usr/bin/bsdtar"

    private func runRar(
        _ volumes: [URL], _ arguments: [String], entries: [ArchiveEntry], writable: String?, directory: String,
        watch: ProcessRunner.Watch, dataOnly: Bool, progress: @escaping @Sendable (Double) -> Void,
        onOutput: (@Sendable (Data) -> Void)? = nil
    ) async throws -> ProcessRunner.Result {
        let paths = volumes.map { $0.path(percentEncoded: false) }
        let total = paths.reduce(Int64(0)) { sum, path in
            var info = stat()
            return stat(path, &info) == 0 ? sum + Int64(info.st_size) : sum
        }
        var watch = watch
        watch.writeLimit = min(watch.writeLimit, Self.writeLimit(entries))
        let percent = Mutex(0)
        let result = try await run(
            Self.bsdtarPath, arguments, password: "", writable: writable, directory: directory, dataOnly: dataOnly,
            inputFiles: paths, onInput: { taken in
                guard total > 0 else { return }
                let value = Int(min(100, Double(taken) / Double(total) * 100))
                let isNew = percent.withLock { last in
                    guard value > last else { return false }
                    last = value
                    return true
                }
                if isNew { progress(Double(value) / 100) }
            }, watch: watch, onOutput: onOutput)
        try Task.checkCancellation()
        guard !result.inputFailed else { throw ExtractorFailure.unreadable }
        guard !result.timedOut, result.status < 128 else { throw ExtractorFailure.unconfirmed }
        return result
    }

    /// More than the listing announces, with room for the file system's own bookkeeping: an archive
    /// that keeps producing data is stopped before it fills the disk.
    static func writeLimit(_ entries: [ArchiveEntry]) -> Int64 {
        var total = Int64(64 * 1024 * 1024) + Int64(entries.count) * 16_384
        for size in entries.lazy.map(\.size) {
            let (next, overflow) = total.addingReportingOverflow(size.addingReportingOverflow(size / 8).partialValue)
            guard !overflow, next >= total else { return .max }
            total = next
        }
        return total
    }

    /// Returns false when bsdtar was not content; the check that has to follow may still find that
    /// every file is right.
    func extractRar(
        _ volumes: [URL], entries: [ArchiveEntry], into destination: String, staging: String,
        watch: ProcessRunner.Watch, progress: @escaping @Sendable (Double) -> Void
    ) async throws -> Bool {
        let result = try await runRar(
            volumes, ["-x", "-f", "-", "-C", destination] + Self.tarOptions, entries: entries, writable: staging,
            directory: destination, watch: watch, dataOnly: false, progress: progress)
        if result.status == 0 { return true }
        let text = result.text.lowercased()
        if text.contains("no space left") { throw ExtractorFailure.diskFull }
        if text.contains("not supported") || text.contains("unsupported") || text.contains("unavailable") {
            throw ExtractorFailure.needsRarSevenZip(.method)
        }
        return false
    }

    /// Unpacks into nothing and checks what goes by. Returns how many files had no checksum.
    func testRar(
        _ volumes: [URL], entries: [ArchiveEntry], watch: ProcessRunner.Watch,
        progress: @escaping @Sendable (Double) -> Void
    ) async throws -> Int {
        var watch = watch
        watch.printsData = true
        let check = Mutex(RarVerification.Stream(entries))
        // Folders make bsdtar end with an error here, so its status is not looked at.
        _ = try await runRar(
            volumes, ["-x", "-O", "-f", "-"], entries: entries, writable: nil, directory: "/", watch: watch,
            dataOnly: true, progress: progress) { data in check.withLock { $0.take(data) } }
        guard let unchecked = check.withLock({ $0.finish() }) else { throw ExtractorFailure.unconfirmed }
        return unchecked
    }
}
