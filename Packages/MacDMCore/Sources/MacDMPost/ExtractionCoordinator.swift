import Foundation
import MacDMModels
import Synchronization

/// Makes sure that a set is extracted once, by whichever member finishes last, even when several
/// finish together.
actor ExtractionCoordinator {
    private var ready: Set<Job.ID> = []
    private var extracted: Set<String> = []

    /// The download's file is in place.
    func finalised(_ id: Job.ID) { ready.insert(id) }

    /// The job is being processed again, so its file is not there yet.
    func forget(_ id: Job.ID) { ready.remove(id) }

    func isFinalised(_ id: Job.ID) -> Bool { ready.contains(id) }

    /// The files of a running extraction, signed before they may go to the Trash.
    private var signatures: [String: String] = [:]

    /// False when this set is being extracted, or these very files already were.
    func claim(_ setID: String, _ source: ArchiveSource) -> Bool {
        let signature = Self.signature(source)
        guard signatures[setID] == nil, !extracted.contains(signature) else { return false }
        signatures[setID] = signature
        return true
    }

    /// The owner asked, so files already extracted are extracted again.
    func claim(_ setID: String, again source: ArchiveSource) -> Bool {
        extracted.remove(Self.signature(source))
        return claim(setID, source)
    }

    func release(_ setID: String, extracted done: Bool) {
        guard let signature = signatures.removeValue(forKey: setID), done else { return }
        extracted.insert(signature)
    }

    /// Which files, of what size and date.
    private static func signature(_ source: ArchiveSource) -> String {
        source.volumes.map { volume in
            var info = stat()
            let path = volume.path(percentEncoded: false)
            guard stat(path, &info) == 0 else { return path }
            return "\(path):\(info.st_size):\(info.st_mtimespec.tv_sec).\(info.st_mtimespec.tv_nsec)"
        }.joined(separator: "|")
    }
}

/// Events for whoever is listening; each call of `stream` gets all later ones.
final class Broadcast<Element: Sendable>: Sendable {
    private let subscribers = Mutex<[UUID: AsyncStream<Element>.Continuation]>([:])

    func stream() -> AsyncStream<Element> {
        let (stream, continuation) = AsyncStream<Element>.makeStream()
        let key = UUID()
        subscribers.withLock { $0[key] = continuation }
        continuation.onTermination = { [weak self] _ in
            self?.subscribers.withLock { $0[key] = nil }
        }
        return stream
    }

    func send(_ element: Element) {
        for continuation in subscribers.withLock({ Array($0.values) }) { continuation.yield(element) }
    }
}
