import Foundation
import MacDMModels
import Synchronization

/// Reading and writing the bytes of `jobs.json`.
///
/// The job array is cut into its elements first. That lets them be decoded on every core, and gives
/// the store each job's bytes so that a save re-encodes only what changed.
enum JobsFile {
    static let sizeLimit = 256 * 1024 * 1024

    struct Contents {
        var schemaVersion: Int
        var jobs: [Job]
        /// The bytes of `jobs[i]`, when they can be written back unchanged; otherwise empty.
        var encoded: [Data]
    }

    /// Upgrades a document from the version that is its key to the next one.
    typealias Migration = @Sendable (inout [String: JSONValue]) throws -> Void

    private struct Header: Decodable {
        var schemaVersion: Int?
    }

    /// `workers`: how many cores to use. With one, all of it happens on the calling thread.
    static func decode(_ data: Data, migrations: [Int: Migration],
                       workers: Int = ProcessInfo.processInfo.activeProcessorCount) throws -> Contents {
        let data = Data(data)  // indices from 0
        let layout = Layout.scan(data)
        // Without the elements the envelope is small and shows the version even when a job from a
        // newer build would not decode.
        var envelope = data
        if let layout { envelope.removeSubrange(layout.arrayContent) }
        let version = try MacDMJSON.decoder().decode(Header.self, from: envelope).schemaVersion
            ?? JobsDocument.currentSchemaVersion

        if version > JobsDocument.currentSchemaVersion {
            let jobs = layout.map { layout in
                layout.elements.compactMap { try? MacDMJSON.decoder().decode(Job.self, from: data[$0]) }
            }
            return Contents(schemaVersion: version, jobs: jobs ?? [], encoded: [])
        }
        if version < JobsDocument.currentSchemaVersion, !migrations.isEmpty {
            var document = try MacDMJSON.decoder().decode([String: JSONValue].self, from: data)
            for step in version..<JobsDocument.currentSchemaVersion { try migrations[step]?(&document) }
            let migrated = try MacDMJSON.encoder().encode(document)
            let jobs = try MacDMJSON.decoder().decode(JobsDocument.self, from: migrated).jobs
            return Contents(schemaVersion: version, jobs: jobs, encoded: [])
        }
        guard let layout else {
            let jobs = try MacDMJSON.decoder().decode(JobsDocument.self, from: data).jobs
            return Contents(schemaVersion: version, jobs: jobs, encoded: [])
        }
        return Contents(schemaVersion: version, jobs: try decodeElements(layout.elements, of: data, workers: workers),
                        encoded: layout.elements.map { Data(data[$0]) })
    }

    private static func decodeElements(_ elements: [Range<Int>], of data: Data, workers: Int) throws -> [Job] {
        guard !elements.isEmpty else { return [] }
        let chunks = workers == 1 ? 1 : max(1, min(workers * 2, elements.count / 64))
        let size = (elements.count + chunks - 1) / chunks
        let results = Mutex([Result<[Job], any Error>?](repeating: nil, count: chunks))
        DispatchQueue.concurrentPerform(iterations: chunks) { chunk in
            let slice = elements[min(chunk * size, elements.count)..<min((chunk + 1) * size, elements.count)]
            let result = Result<[Job], any Error> {
                guard let first = slice.first, let last = slice.last else { return [] }
                // The bytes between elements are included, so the decoder checks the commas too.
                var array = Data("[".utf8)
                array.append(data[first.lowerBound..<last.upperBound])
                array.append(UInt8(ascii: "]"))
                return try MacDMJSON.decoder().decode([Job].self, from: array)
            }
            results.withLock { $0[chunk] = result }
        }
        return try results.withLock { $0 }.flatMap { try $0?.get() ?? [] }
    }

    static func encode(_ job: Job) throws -> Data {
        try MacDMJSON.encoder().encode(job)
    }

    /// The same bytes as encoding a `JobsDocument`: keys in order, no spacing.
    static func assemble(_ elements: [Data]) -> Data {
        var data = Data()
        data.reserveCapacity(elements.reduce(64) { $0 + $1.count + 1 })
        data.append(contentsOf: "{\"jobs\":[".utf8)
        for (index, element) in elements.enumerated() {
            if index > 0 { data.append(UInt8(ascii: ",")) }
            data.append(element)
        }
        data.append(contentsOf: "],\"schemaVersion\":\(JobsDocument.currentSchemaVersion)}".utf8)
        return data
    }

    /// Where the elements of the top-level `jobs` array are. It only finds boundaries; the decoder
    /// judges whether what lies between them is valid. nil for anything unexpected.
    struct Layout {
        var arrayContent: Range<Int>
        var elements: [Range<Int>]

        static func scan(_ data: Data) -> Layout? {
            data.withUnsafeBytes { raw in
                var scanner = Scanner(bytes: raw.bindMemory(to: UInt8.self))
                return scanner.document()
            }
        }
    }

    private struct Scanner {
        let bytes: UnsafeBufferPointer<UInt8>
        var index = 0

        mutating func document() -> Layout? {
            var layout: Layout?
            guard take("{") else { return nil }
            repeat {
                skipSpace()
                let start = index
                guard skipString() else { return nil }
                let isJobs = bytes[start..<index].elementsEqual("\"jobs\"".utf8)
                guard take(":") else { return nil }
                skipSpace()
                if isJobs {
                    guard layout == nil, let found = array() else { return nil }
                    layout = found
                } else {
                    guard skipValue() else { return nil }
                }
            } while take(",")
            guard take("}") else { return nil }
            skipSpace()
            return index == bytes.count ? layout : nil
        }

        private mutating func array() -> Layout? {
            guard take("[") else { return nil }
            let contentStart = index
            var elements: [Range<Int>] = []
            skipSpace()
            if peek != UInt8(ascii: "]") {
                repeat {
                    skipSpace()
                    let start = index
                    guard peek == UInt8(ascii: "{"), skipValue() else { return nil }
                    elements.append(start..<index)
                } while take(",")
            }
            skipSpace()
            let contentEnd = index
            guard take("]") else { return nil }
            return Layout(arrayContent: contentStart..<contentEnd, elements: elements)
        }

        private var peek: UInt8? { index < bytes.count ? bytes[index] : nil }

        private mutating func skipSpace() {
            while let byte = peek, byte == 0x20 || byte == 0x09 || byte == 0x0A || byte == 0x0D { index += 1 }
        }

        private mutating func take(_ character: Unicode.Scalar) -> Bool {
            skipSpace()
            guard peek == UInt8(ascii: character) else { return false }
            index += 1
            return true
        }

        // These two loops visit nearly every byte of the file, so they avoid calls and optionals, which
        // cost most of the load time in debug builds.
        private mutating func skipString() -> Bool {
            guard peek == 0x22 else { return false }  // "
            var at = index + 1
            let end = bytes.count
            while at < end {
                let byte = bytes[at]
                if byte == 0x22 {
                    index = at + 1
                    return true
                }
                at &+= byte == 0x5C ? 2 : 1  // a backslash escapes the next byte
            }
            return false
        }

        private mutating func skipValue() -> Bool {
            var depth = 0
            let end = bytes.count
            while index < end {
                switch bytes[index] {
                case 0x22:  // "
                    guard skipString() else { return false }
                    if depth == 0 { return true }
                    continue
                case 0x7B, 0x5B:  // { [
                    depth &+= 1
                case 0x7D, 0x5D:  // } ]
                    if depth == 0 { return true }  // ends a number or literal
                    depth &-= 1
                    if depth == 0 {
                        index &+= 1
                        return true
                    }
                case 0x2C:  // ,
                    if depth == 0 { return true }
                default:
                    break
                }
                index &+= 1
            }
            return false
        }
    }
}
