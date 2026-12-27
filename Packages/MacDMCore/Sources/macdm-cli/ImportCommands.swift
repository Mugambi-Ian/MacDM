import Foundation
import MacDMImport
import MacDMModels

/// `import-preview` and `meta-dump`. Both only read, and print no query strings, cookies, or headers.
enum ImportCommands {
    static func preview(stateFile: String) async -> Int32 {
        let file = URL(filePath: stateFile, directoryHint: .notDirectory).absoluteURL
        let paths = AppPaths.current()
        let nothing = Nothing(settings: Settings(paths: paths))
        let importer = HyperDMImporter(
            environment: ImportEnvironment(paths: paths, existingJobs: { [] }, inserter: nothing, resumeStore: nothing,
                                           secrets: nothing, settings: nothing, isHyperDMRunning: { false }),
            stateFile: file)
        let plan: ImportPlan
        do {
            plan = try await importer.makePlan()
        } catch ImportError.notFound {
            return fail("no such file")
        } catch ImportError.unreadable(let reason) {
            return fail(reason)
        } catch {
            return fail("the file could not be read")
        }

        print("Nothing is written. This tool cannot tell whether Hyper Download Manager is running;")
        print("partial downloads can be carried over only when it is not.\n")
        print("Downloads: \(plan.jobs.count)")
        for item in plan.jobs {
            let size = item.job.totalBytes.map(bytes) ?? "unknown size"
            print("  \(printable(item.job.name)) (\(size), \(item.job.status.rawValue))")
            print("    \(describe(item.action))")
            for warning in item.warnings { print("    warning: \(printable(warning))") }
        }
        print("Settings imported: \(plan.settingsImported.map(printable).joined(separator: ", "))")
        print("Settings skipped: \(plan.settingsSkipped.map(printable).joined(separator: ", "))")
        print("Unmapped: \(plan.unmapped.keys.sorted().map(printable).joined(separator: ", "))")
        for warning in plan.warnings { print("warning: \(printable(warning))") }
        return EXIT_SUCCESS
    }

    static func dump(metaFile: String) -> Int32 {
        let meta: HyperDMMeta
        do {
            let handle = try FileHandle(forReadingFrom: URL(filePath: metaFile))
            defer { try? handle.close() }
            // One byte more than the parser accepts, so that it can refuse a longer file.
            meta = try HyperDMMeta.parse(try handle.read(upToCount: 1 << 20 + 1) ?? Data())
        } catch let error as HyperDMMetaError {
            return fail("not a valid progress file (\(error))")
        } catch {
            return fail("the file could not be read")
        }
        let received = meta.segments.reduce(0) { $0 + $1.received }
        print("url            \(printable(URL(string: meta.url)?.redacted ?? "<url>"))")
        print("name hash      \(HyperDMMeta.hash8(url: meta.url))")
        print("total          \(meta.total)")
        print("etag           \(printable(meta.etag ?? "none"))")
        print("last-modified  \(printable(meta.lastModified ?? "none"))")
        print("dest           \(printable(meta.dest))")
        print("received       \(received)")
        print("segments       \(meta.segments.count)")
        for segment in meta.segments { print("  \(segment.start) ..< \(segment.end)  cursor \(segment.cursor)") }
        return EXIT_SUCCESS
    }

    private static func describe(_ action: PlannedAction) -> String {
        switch action {
        case .adopt(let candidate):
            "import and continue from \(bytes(candidate.recordedBytes)) of \(bytes(candidate.meta.total))"
                + (candidate.needsFullCopy ? " (needs a full copy)" : "")
        case .importFresh(let reason): "import, start from the beginning: \(reason)"
        case .skip(let reason): "skip: \(reason)"
        }
    }

    private static func bytes(_ count: Int64) -> String { count.formatted(.byteCount(style: .file)) }

    /// Text from HyperDM's files must not reach the terminal as control sequences.
    private static func printable(_ text: String) -> String {
        String(String.UnicodeScalarView(text.unicodeScalars.map { $0.properties.generalCategory == .control ? "?" : $0 }))
    }

    private static func fail(_ message: String) -> Int32 {
        FileHandle.standardError.write(Data("macdm-cli: \(message)\n".utf8))
        return EXIT_FAILURE
    }

    /// Stores that hold nothing: a preview must not touch MacDM's own data.
    private struct Nothing: JobInserting, ResumeStoring, SecretStoring, SettingsStoring {
        var settings: Settings
        func insert(_ jobs: [Job]) async {}
        func load(_ id: Job.ID) throws -> ResumeState? { nil }
        func save(_ state: ResumeState) throws {}
        func delete(_ id: Job.ID) {}
        func get(_ key: SecretKey) throws -> String? { nil }
        func set(_ value: String?, for key: SecretKey) throws {}
        func removeAll(forJob id: Job.ID) throws {}
        func load() async throws -> Settings { settings }
        func update(_ change: @Sendable (inout Settings) -> Void) async throws -> Settings { settings }
    }
}
