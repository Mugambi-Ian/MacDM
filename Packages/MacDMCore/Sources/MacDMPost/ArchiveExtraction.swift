import Foundation
import MacDMModels

/// The procedure of spec/09 section 5.4 for one archive.
struct ArchiveExtraction: Sendable {
    enum Outcome: Sendable, Equatable {
        /// `trashed` counts volumes moved to the Trash afterwards. `verified`: every file was
        /// checked against a checksum.
        case extracted(folder: URL, trashed: Int, warnings: [String], verified: Bool)
        case tested(verified: Bool)
        case missingPart(Int)
        case noExtractor
        case hostile
        case damaged
        case passwordNeeded
        case needsRarSevenZip(ExtractorFailure.RarNeed)
        /// bsdtar's result is not what the archive's headers say it should be.
        case unconfirmed
        case diskFull(JobError)
        case failed(String)
        /// It did not work, for the reason inside, and what was unpacked until then is in `folder`.
        indirect case kept(folder: URL, Outcome)

        /// The reason, without where the files went.
        var cause: Outcome { if case .kept(_, let inner) = self { inner.cause } else { self } }
    }

    var environment: PostEnvironment
    var trash: PostProcessor.Trash
    /// Free bytes on the volume holding a folder.
    var availableSpace: @Sendable (URL) -> Int64?
    /// When a bsdtar unpacking RAR is given up on; 7-Zip gets longer.
    var rarWatch = ProcessRunner.Watch()
    /// Where the extracted folder goes. Nil: beside the archive.
    var destination: URL?
    /// Whether the owner said, with "Stop", that what a stopped unpacking made may be removed.
    var discardsWhenStopped: @Sendable () -> Bool = { false }

    static let stagingSuffix = ".macdm-extracting"
    static let maximumPrompts = 10

    static func volumeSpace(_ folder: URL) -> Int64? {
        let keys: Set<URLResourceKey> = [.volumeAvailableCapacityForImportantUsageKey, .volumeAvailableCapacityKey]
        guard let values = try? folder.resourceValues(forKeys: keys) else { return nil }
        // Zero from the first means the volume does not offer it.
        if let important = values.volumeAvailableCapacityForImportantUsage, important > 0 { return important }
        return values.volumeAvailableCapacity.map(Int64.init)
    }

    /// `key` names the archive in the secret store. With `testOnly` nothing is written.
    /// `report` is told what is being done: `.stage(.checkingArchive)` for the reading through, with
    /// fractions of that, then `.stage(.extracting)`, the size of what is unpacked where the listing
    /// gives it, and fractions of the unpacking, which begin at nothing again.
    func run(
        _ source: ArchiveSource, key: String, testOnly: Bool, report: @escaping @Sendable (PostEvent) -> Void
    ) async throws -> Outcome {
        if let missing = source.missingPart { return .missingPart(missing) }
        let folder = destination ?? source.first.deletingLastPathComponent()
        let zip = source.format == .zip && source.style == nil ? ZipPeek(source.first) : ZipPeek()

        guard var extractor = await Extractor.choose(
            for: source, encrypted: zip.isEncrypted, macMetadata: zip.hasMacMetadata, tools: environment.tools,
            clock: environment.clock)
        else { return .noExtractor }
        if extractor.kind == .sevenZip { extractor.watch = rarWatch.patient }

        let stored = try? environment.secrets.get(.archivePassword(setID: key))
        var password = stored ?? ""
        var reply: ArchivePasswordReply?
        var prompts = 0
        var volumesRead: Int?
        var listed: [ArchiveEntry]?
        var usesBsdtarForRar = false

        while true {
            try Task.checkCancellation()
            listed = nil
            do throws(ExtractorFailure) {
                let listing = try await Self.typed { try await extractor.list(source, password: password) }
                volumesRead = listing.volumes
                listed = listing.entries
                if let entries = listing.entries {
                    if ArchiveListing.isHostile(entries) { return .hostile }
                    if source.format == .rar, !extractor.unpacksRar {
                        switch RarPlan(entries) {
                        case .sevenZip: break
                        case .bsdtar: usesBsdtarForRar = true
                        case .needsRarSevenZip(let need): return .needsRarSevenZip(need)
                        }
                    }
                }
                if !testOnly, let refusal = space(for: source, entries: listing.entries ?? [], in: folder) { return refusal }
                if usesBsdtarForRar { break }
                report(.stage(.checkingArchive))
                try await Self.typed { try await extractor.test(source, password: password) { report(.fraction($0)) } }
                break
            } catch {
                guard error == .wrongPassword else { return try outcome(for: error, source) }
                // Even its names are encrypted. Asking for the password of something that then turns
                // out to be compressed would be asking for nothing.
                if listed == nil, source.format == .rar, !extractor.unpacksRar { return .needsRarSevenZip(.password) }
                guard prompts < Self.maximumPrompts, let answer = await environment.prompt.archivePassword(
                    archiveName: source.first.lastPathComponent, previousWasWrong: prompts > 0)
                else {
                    try Task.checkCancellation()
                    return .passwordNeeded
                }
                prompts += 1
                reply = answer
                // A line break would end the password early on standard input.
                password = answer.password.contains(where: \.isNewline) || answer.password.utf8.contains(0)
                    ? "" : answer.password
            }
        }
        if let reply, reply.remember, !password.isEmpty {
            try? environment.secrets.set(password, for: .archivePassword(setID: key))
        }
        // Only what was read: a stray file that looks like a later volume is not part of it.
        let volumes = Array(source.volumes.prefix(volumesRead ?? source.volumes.count))
        if testOnly {
            guard usesBsdtarForRar else { return .tested(verified: true) }
            do throws(ExtractorFailure) {
                report(.stage(.checkingArchive))
                let unchecked = try await Self.typed {
                    try await extractor.testRar(volumes, entries: listed ?? [], watch: rarWatch) { report(.fraction($0)) }
                }
                return .tested(verified: unchecked == 0)
            } catch {
                return try outcome(for: error, source)
            }
        }
        report(.stage(.extracting))
        if let bytes = listed?.reduce(Int64(0), { $0 + max(0, $1.size) }), bytes > 0 { report(.size(bytes)) }
        return try await extract(source, volumes: volumes, with: extractor, password: password, listed: listed,
                                 usesBsdtarForRar: usesBsdtarForRar) { report(.fraction($0)) }
    }

    /// Keeps the typed error through a call that can also be cancelled.
    private static func typed<Value: Sendable>(_ work: () async throws -> Value) async throws(ExtractorFailure) -> Value {
        do {
            return try await work()
        } catch let failure as ExtractorFailure {
            throw failure
        } catch {
            // Only cancellation is left, which the caller checks for.
            throw .damaged
        }
    }

    private func outcome(for failure: ExtractorFailure, _ source: ArchiveSource) throws -> Outcome {
        try Task.checkCancellation()
        switch failure {
        case .wrongPassword: return .passwordNeeded
        case .missingVolume(let number): return .missingPart(number ?? source.volumes.count + 1)
        case .damaged: return .damaged
        case .diskFull: return .diskFull(EngineError.insufficientDiskSpace(needed: 0, available: 0).jobError())
        case .needsSevenZip: return .noExtractor
        case .needsRarSevenZip(let need): return .needsRarSevenZip(need)
        case .unsupportedMethod: return .failed("It is compressed in a way that this copy of 7-Zip cannot unpack.")
        case .unconfirmed: return .unconfirmed
        case .unreadable: return .failed("Its files could not be read from the disk.")
        }
    }

    /// At least as much as the volumes themselves, and as much as the listing says will come out.
    private func space(for source: ArchiveSource, entries: [ArchiveEntry], in folder: URL) -> Outcome? {
        func sum(_ sizes: [Int64]) -> Int64 {
            sizes.reduce(0) { total, size in
                let (next, overflow) = total.addingReportingOverflow(max(0, size))
                return overflow ? Int64.max : next
            }
        }
        let volumes = sum(source.volumes.map { volume in
            var info = stat()
            return stat(volume.path(percentEncoded: false), &info) == 0 ? Int64(info.st_size) : 0
        })
        let needed = max(volumes, sum(entries.map(\.size)))
        guard let available = availableSpace(folder), available < needed else { return nil }
        return .diskFull(EngineError.insufficientDiskSpace(needed: needed, available: available).jobError())
    }

    /// For an archive whose content is not known beforehand: the free space, less some for everything
    /// else on the disk and for what is written before the limit is noticed.
    static func spaceLimit(_ available: Int64) -> Int64 { max(0, available - min(available / 10, 4 << 30)) }

    /// What an unpacking came to, before anything is given its name.
    private enum Unpacked {
        case complete(warnings: [String], verified: Bool)
        /// The tool stopped early, or what it made is not what the archive says.
        case refused(Outcome)
    }

    /// Nothing that was unpacked is ever removed here, whatever went wrong with it: only the owner
    /// discards (owner, 2026-12-28). A finished unpacking gets the archive's name, with warnings for
    /// what was found in it; an unfinished one is kept beside it as "name (incomplete)".
    private func extract(
        _ source: ArchiveSource, volumes: [URL], with extractor: Extractor, password: String, listed: [ArchiveEntry]?,
        usesBsdtarForRar: Bool, progress: @escaping @Sendable (Double) -> Void
    ) async throws -> Outcome {
        let folder = destination ?? source.first.deletingLastPathComponent()
        let name = Self.folderName(source.base)
        guard let staging = Self.makeStaging(in: folder, name: name) else {
            return .failed("The folder to extract into could not be made.")
        }
        let content = staging + "/content"
        guard mkdir(content, 0o755) == 0 else {
            rmdir(staging)
            return .failed("The folder to extract into could not be made.")
        }
        let mark = Quarantine.read(source.first)

        let unpacked: Unpacked
        do {
            unpacked = try await unpack(source, volumes: volumes, with: extractor, password: password, listed: listed,
                                        usesBsdtarForRar: usesBsdtarForRar, content: content, staging: staging, progress: progress)
        } catch {
            // Stopped. Only the owner's own "Stop" says that what there is may go.
            if discardsWhenStopped() {
                Self.remove(staging)
            } else {
                _ = Self.keepUnfinished(content, staging: staging, in: folder, as: name, quarantine: mark)
            }
            throw error
        }

        switch unpacked {
        case .refused(let outcome):
            guard let kept = Self.keepUnfinished(content, staging: staging, in: folder, as: name, quarantine: mark) else {
                return outcome
            }
            return .kept(folder: kept, outcome)
        case .complete(var warnings, let verified):
            warnings += ExtractedTree.examine(URL(filePath: content, directoryHint: .isDirectory), quarantine: mark).warnings
            guard (try? FileManager.default.contentsOfDirectory(atPath: content))?.isEmpty == false else {
                rmdir(content)
                _ = Self.clear(staging)
                return .failed("The archive had nothing that could be extracted.")
            }
            guard let destination = Self.move(content, into: folder, as: name) else {
                return .failed("""
                    The extracted folder could not be given its name. It is in \
                    “\((staging as NSString).lastPathComponent)”.
                    """)
            }
            if let left = Self.clear(staging) {
                warnings.append("It also made “\(left.first)” beside its own folder, which was left in “\(left.folder)”.")
            }
            var trashed = 0
            if environment.settings().afterExtract == .trash, warnings.isEmpty {
                for volume in volumes {
                    do {
                        try await trash(volume)
                        trashed += 1
                    } catch {
                        warnings.append("“\(volume.lastPathComponent)” could not be moved to the Trash.")
                    }
                }
            }
            return .extracted(folder: destination, trashed: trashed, warnings: warnings, verified: verified)
        }
    }

    /// Runs the tool and compares what it made with what the archive says. Moves and removes nothing.
    private func unpack(
        _ source: ArchiveSource, volumes: [URL], with extractor: Extractor, password: String, listed: [ArchiveEntry]?,
        usesBsdtarForRar: Bool, content: String, staging: String, progress: @escaping @Sendable (Double) -> Void
    ) async throws -> Unpacked {
        let folder = destination ?? source.first.deletingLastPathComponent()
        // Two tools can read one file differently, so what was listed is no promise.
        let isListed = listed != nil
        let available = availableSpace(folder)
        let limit = listed.map(Extractor.writeLimit) ?? available.map(Self.spaceLimit) ?? .max
        let listed = listed ?? []
        func tooMuch() -> Outcome? {
            let size = ExtractedTree.size(content)
            guard size > limit else { return nil }
            guard !isListed else { return .failed("It holds more than it says.") }
            return .diskFull(EngineError.insufficientDiskSpace(needed: max(size, available ?? 0), available: available ?? 0).jobError())
        }
        var warnings: [String] = []
        var verified = true
        do {
            if usesBsdtarForRar {
                // The rest of the bar is for the check.
                let clean = try await extractor.extractRar(
                    volumes, entries: listed, into: content, staging: staging, watch: rarWatch) { progress($0 * 0.9) }
                if !clean { warnings.append("The unpacker reported problems; check the extracted files.") }
            } else {
                let clean = try await extractor.extract(
                    source, password: password, into: content, staging: staging, limit: limit,
                    watchesFolder: !isListed, progress: progress)
                if !clean { warnings.append("7-Zip reported problems; check the extracted files.") }
            }
        } catch let failure as ExtractorFailure {
            try Task.checkCancellation()
            if !isListed, let refusal = tooMuch() { return .refused(refusal) }
            return .refused(try outcome(for: failure, source))
        }
        try Task.checkCancellation()
        if let refusal = tooMuch() { return .refused(refusal) }
        if usesBsdtarForRar {
            // The check reads every file, which the walk makes possible.
            _ = ExtractedTree.examine(URL(filePath: content, directoryHint: .isDirectory), quarantine: nil)
            switch try RarVerification.check(content, listed, progress: { progress(0.9 + $0 * 0.1) }) {
            case .correct(let unchecked):
                if unchecked > 0 {
                    verified = false
                    warnings.append("Extracted files whose size is right but whose checksum could not be confirmed: \(unchecked).")
                }
            case .collision: return .refused(.failed("Two of its files have names that this disk cannot tell apart."))
            case .wrong: return .refused(.unconfirmed)
            }
        }
        if extractor.kind == .sevenZip {
            let lost = listed.count { entry in
                var info = stat()
                return entry.isSymbolicLink && lstat(content + "/" + entry.path, &info) != 0
            }
            if lost > 0 { warnings.append("Links in the archive that were left out: \(lost).") }
        }
        return .complete(warnings: warnings, verified: verified)
    }

    // MARK: Folders

    static func folderName(_ base: String) -> String {
        var name = FileName.sanitise(base)
        while name.utf8.count > 200 { name.removeLast() }
        return name.isEmpty || name == "." || name == ".." ? "Extracted" : name
    }

    /// A folder of our own, never one that was there before.
    private static func makeStaging(in folder: URL, name: String) -> String? {
        guard let parent = ExtractedTree.realPath(folder.path(percentEncoded: false)) else { return nil }
        for number in 0..<100 {
            let path = parent + "/" + name + (number == 0 ? "" : " (\(number))") + stagingSuffix
            if mkdir(path, 0o700) == 0 { return path }
            guard errno == EEXIST else { break }
        }
        return nil
    }

    /// Renames without replacing anything.
    private static func move(_ content: String, into folder: URL, as name: String) -> URL? {
        for number in 0..<1_000 {
            let url = folder.appending(path: number == 0 ? name : "\(name) (\(number))", directoryHint: .isDirectory)
            let path = url.path(percentEncoded: false).trimmingSuffix("/")
            var info = stat()
            guard lstat(path, &info) != 0 else { continue }
            if renamex_np(content, path, UInt32(RENAME_EXCL)) == 0 { return url }
            if errno == ENOTSUP, rename(content, path) == 0 { return url }
            guard errno == EEXIST else { break }
        }
        return nil
    }

    static let unfinishedSuffix = " (incomplete)"

    /// Puts an unpacking that did not finish beside the archive under a name that says so. Nil when
    /// there was nothing in it. The files are made safe to keep first: links that point outside go.
    private static func keepUnfinished(
        _ content: String, staging: String, in folder: URL, as name: String, quarantine mark: Data?
    ) -> URL? {
        _ = ExtractedTree.examine(URL(filePath: content, directoryHint: .isDirectory), quarantine: mark)
        guard (try? FileManager.default.contentsOfDirectory(atPath: content))?.isEmpty == false else {
            rmdir(content)
            _ = clear(staging)
            return nil
        }
        guard let kept = move(content, into: folder, as: name + unfinishedSuffix) else {
            return URL(filePath: staging, directoryHint: .isDirectory)
        }
        _ = clear(staging)
        return kept
    }

    /// Takes the working folder away once it is empty. What the Finder leaves in a folder that was
    /// looked at does not count. Anything else stays where it is and is named.
    private static func clear(_ staging: String) -> (first: String, folder: String)? {
        unlink(staging + "/.DS_Store")
        if rmdir(staging) == 0 { return nil }
        let left = ((try? FileManager.default.contentsOfDirectory(atPath: staging)) ?? []).sorted()
        guard let first = left.first else { return nil }
        return (first, (staging as NSString).lastPathComponent)
    }

    /// Removes what we made, including folders an archive made unwritable. Only for a stop that the
    /// owner asked for.
    private static func remove(_ staging: String) {
        if (try? FileManager.default.removeItem(atPath: staging)) != nil { return }
        _ = ExtractedTree.secure(URL(filePath: staging, directoryHint: .isDirectory), quarantine: nil)
        try? FileManager.default.removeItem(atPath: staging)
    }
}

/// The two things about a zip file that decide who extracts it, read from its central directory.
struct ZipPeek: Sendable, Equatable {
    var isEncrypted = false
    var hasMacMetadata = false

    init() {}

    init(_ file: URL) {
        guard let handle = try? FileHandle(forReadingFrom: file) else { return }
        defer { try? handle.close() }
        guard let size = try? handle.seekToEnd() else { return }
        // The end record, then as much of the directory as is reasonable to read.
        let tailSize = min(size, 65_536 + 22)
        guard (try? handle.seek(toOffset: size - tailSize)) != nil,
              let tail = try? handle.read(upToCount: Int(tailSize)).map({ [UInt8]($0) }), tail.count >= 22 else { return }
        var end = tail.count - 22
        while end >= 0, !(tail[end] == 0x50 && tail[end + 1] == 0x4b && tail[end + 2] == 5 && tail[end + 3] == 6) { end -= 1 }
        guard end >= 0 else { return }
        let value = { (bytes: [UInt8], at: Int, length: Int) -> UInt64 in
            (0..<length).reduce(0) { $0 | UInt64(bytes[at + $1]) << (8 * $1) }
        }
        let length = min(value(tail, end + 12, 4), 8 * 1024 * 1024)
        let offset = value(tail, end + 16, 4)
        guard offset < size, (try? handle.seek(toOffset: offset)) != nil,
              let directory = try? handle.read(upToCount: Int(length)).map({ [UInt8]($0) }) else { return }
        var at = 0
        while at + 46 <= directory.count, value(directory, at, 4) == 0x0201_4b50 {
            if value(directory, at + 8, 2) & 1 == 1 { isEncrypted = true }
            let nameLength = Int(value(directory, at + 28, 2))
            let next = at + 46 + nameLength + Int(value(directory, at + 30, 2)) + Int(value(directory, at + 32, 2))
            if at + 46 + nameLength <= directory.count,
               directory[(at + 46)..<(at + 46 + nameLength)].starts(with: Array("__MACOSX/".utf8)) {
                hasMacMetadata = true
            }
            at = next
        }
    }
}
