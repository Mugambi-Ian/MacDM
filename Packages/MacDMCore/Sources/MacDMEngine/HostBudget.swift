import Foundation
import MacDMModels
import os

/// Divides what one host is asked for among the downloads that use it (spec/01 section 6.6), so
/// that several parts from one server together open no more connections than one of them may.
final class HostBudget: Sendable {
    /// The connections all downloads together may have to one host.
    let perHost: Int
    /// What each download has or is about to have, by host.
    private let wants = OSAllocatedUnfairLock(initialState: [String: [Job.ID: Int]]())

    init(perHost: Int = ConnectionPolicy.maximumConnections) {
        self.perHost = perHost
    }

    /// Says what `job` wants on each of its hosts, and returns how many it may have there. Hosts it
    /// no longer names are given up.
    @discardableResult
    func update(_ job: Job.ID, wants new: [String: Int]) -> [String: Int] {
        wants.withLock { wants in
            for host in Array(wants.keys) where new[host] == nil {
                wants[host]?[job] = nil
                if wants[host]?.isEmpty == true { wants[host] = nil }
            }
            var shares: [String: Int] = [:]
            for (host, count) in new {
                wants[host, default: [:]][job] = max(0, count)
                shares[host] = Self.share(of: perHost, others: (wants[host] ?? [:]).filter { $0.key != job }.map(\.value))
            }
            return shares
        }
    }

    func leave(_ job: Job.ID) { update(job, wants: [:]) }

    /// What is left for one that would take all it can get: the others keep what they want up to an
    /// equal part, and what they leave of theirs goes to those that want more.
    static func share(of total: Int, others: [Int]) -> Int {
        var left = total
        var takers = others.count + 1
        for want in others.sorted() {
            guard want <= left / takers else { break }
            left -= want
            takers -= 1
        }
        return max(1, left / takers)
    }
}
