import Foundation
import MacDMModels

/// Made-up jobs for the Debug menu, launch arguments, and tests. Hosts are under `example.com`.
enum SampleData {
    private static let names = [
        "holiday-footage", "live-session", "annual-report", "project-backup", "Installer", "wallpaper", "dataset",
    ]
    private static let extensions = ["mp4", "flac", "pdf", "zip", "dmg", "png", "bin"]

    /// Mostly completed history, with a little of every other state.
    static func jobs(_ count: Int, directory: String) -> [Job] {
        let now = Date.now.roundedToMilliseconds
        return (0..<max(0, count)).map { index in
            let kind = index % names.count
            let name = "\(names[kind])-\(String(format: "%04d", index)).\(extensions[kind])"
            let total = Int64(5_000_000 + (index * 7_919_113) % 3_000_000_000)
            let status: JobStatus = switch index {
            case 0..<6: .queued
            case 6..<9: .paused
            case 9: .failed
            default: index % 97 == 0 ? .paused : .completed
            }
            let url = URL(string: "https://files\(index % 5).example.com/sample/\(name)")!
            let created = now.addingTimeInterval(-Double(count - index) * 60)
            return Job(
                name: name, sources: [Source(url: url)], destinationDirectory: directory,
                finalPath: status == .completed ? "\(directory)/\(name)" : nil,
                totalBytes: total,
                receivedBytes: status == .completed ? total : status == .queued ? 0 : total / 3,
                status: status, queueIndex: index + 1, createdAt: created,
                completedAt: status == .completed ? created.addingTimeInterval(30) : nil,
                lastError: status == .failed ? EngineError.linkExpired(host: url.host() ?? "").jobError() : nil)
        }
    }

    /// A handful covering each kind of row, for a quick look and for the UI tests.
    static func demo(directory: String, writeFiles: Bool) -> [Job] {
        func job(_ index: Int, _ name: String, _ status: JobStatus, total: Int64, received: Int64 = 0) -> Job {
            Job(name: name, sources: [Source(url: URL(string: "https://demo.example.com/\(name)")!)],
                destinationDirectory: directory, totalBytes: total, receivedBytes: received, status: status,
                queueIndex: index, createdAt: Date.now.addingTimeInterval(Double(index - 10) * 3600).roundedToMilliseconds)
        }
        var done = job(1, "Finished Report.pdf", .completed, total: 2_400_000, received: 2_400_000)
        done.completedAt = Date.now.roundedToMilliseconds
        done.finalPath = writeFiles ? SampleQueue.writePlaceholder(done) : "\(directory)/\(done.name)"
        var failed = job(4, "Old Archive.zip", .failed, total: 700_000_000, received: 120_000_000)
        failed.lastError = EngineError.linkExpired(host: "demo.example.com").jobError()
        return [
            done,
            job(2, "Big Movie.mp4", .queued, total: 4_200_000_000),
            job(3, "Paused Installer.dmg", .paused, total: 812_000_000, received: 300_000_000),
            failed,
        ]
    }
}
