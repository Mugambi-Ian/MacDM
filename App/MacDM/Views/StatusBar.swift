import MacDMModels
import SwiftUI

struct StatusBar: View {
    let model: AppModel
    @State private var freeSpace: Int64?
    @State private var lastAnnouncement = ContinuousClock.now - .seconds(10)

    var body: some View {
        let summary = model.summary
        HStack(spacing: 8) {
            Text(Self.activity(summary, timeLeft: model.timeLeft))
                .monospacedDigit()
                .accessibilityIdentifier("status.activity")
            if let upload = Self.upload(summary) {
                Label(upload, systemImage: "arrow.up").monospacedDigit().accessibilityIdentifier("status.upload")
            }
            if let limit = summary.effectiveGlobalLimit {
                Label("limited to \(Format.speed(Double(limit)))", systemImage: "tortoise")
            }
            Spacer(minLength: 12)
            if let freeSpace {
                Text("\(Format.bytes(freeSpace)) free")
            }
            if let change = summary.nextScheduleChange {
                let time = change.date.formatted(date: .omitted, time: .shortened)
                if change.resumes {
                    Text("Downloads resume at \(time)")
                } else {
                    Text("Downloads pause at \(time)")
                }
            }
        }
        .lineLimit(1)
        .font(.callout)
        .foregroundStyle(.secondary)
        .padding(.horizontal, 12)
        .padding(.vertical, 5)
        .background(.bar)
        .overlay(alignment: .top) { Divider() }
        .task(id: model.settings.downloadDirectory) {
            while !Task.isCancelled {
                freeSpace = Self.freeSpace(model.settings.downloadDirectory)
                try? await Task.sleep(for: .seconds(30))
            }
        }
        .onChange(of: summary.running) { announce(Self.activity(summary)) }
    }

    /// `timeLeft`: until all of them are done, where it is known.
    static func activity(_ summary: QueueSummary, timeLeft: Duration? = nil) -> String {
        guard summary.running > 0 else { return String(localized: "No active downloads") }
        let speed = Format.speed(summary.totalBytesPerSecond)
        guard let timeLeft else { return String(localized: "\(summary.running) active — \(speed)") }
        return String(localized: "\(summary.running) active — \(speed) — \(Format.timeLeft(timeLeft)) left")
    }

    /// nil when no torrent uploads.
    static func upload(_ summary: QueueSummary) -> String? {
        guard summary.seeding > 0 || summary.uploadBytesPerSecond >= 1 else { return nil }
        let speed = Format.speed(summary.uploadBytesPerSecond)
        return summary.seeding > 0 ? String(localized: "\(summary.seeding) seeding — \(speed)") : speed
    }

    /// At most every 10 seconds.
    private func announce(_ text: String) {
        let now = ContinuousClock.now
        guard now - lastAnnouncement >= .seconds(10) else { return }
        lastAnnouncement = now
        AccessibilityNotification.Announcement(text).post()
    }

    /// Of the volume holding the download folder, which may not exist yet.
    static func freeSpace(_ path: String) -> Int64? {
        var url = URL(filePath: path, directoryHint: .isDirectory)
        while url.path.count > 1 && !FileManager.default.fileExists(atPath: url.path) {
            url.deleteLastPathComponent()
        }
        let values = try? url.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey])
        return values?.volumeAvailableCapacityForImportantUsage
    }
}
