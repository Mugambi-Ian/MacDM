import Foundation
import MacDMModels
import Synchronization

/// Pieces in memory on their way to the disk, of all torrents together (spec/13 section 20.19). A
/// torrent may always have one, so that none stands still because of the others.
final class WriteCache: Sendable {
    static let limit = 64 << 20

    let limit: Int
    private let used = Mutex<[Job.ID: Int]>([:])

    init(limit: Int = WriteCache.limit) { self.limit = limit }

    var total: Int { used.withLock { $0.values.reduce(0, +) } }

    /// `start` may take pieces into memory as long as the torrent has no more than what it is given.
    /// It returns what it took and how much the torrent has then.
    func take(_ id: Job.ID, _ start: (_ limit: Int) -> (blocks: [BlockRequest]?, held: Int)) -> [BlockRequest]? {
        used.withLock { used in
            used[id] = nil
            let (blocks, held) = start(max(0, limit - used.values.reduce(0, +)))
            if held > 0 { used[id] = held }
            return blocks
        }
    }

    /// The torrent has verified, dropped or ended something.
    func report(_ id: Job.ID, _ bytes: Int) { used.withLock { $0[id] = bytes > 0 ? bytes : nil } }
}

extension PiecePicker {
    mutating func run<T>(_ change: (inout PiecePicker) -> T) -> T { change(&self) }
}
