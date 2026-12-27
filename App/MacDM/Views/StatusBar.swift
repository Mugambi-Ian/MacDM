import MacDMModels
import SwiftUI

struct StatusBar: View {
    let model: AppModel
    @State private var freeSpace: Int64?
    @State private var lastAnnouncement = ContinuousClock.now - .seconds(10)

    var body: some View {
        let summary = model.summary
        HStack(spacing: 8) {
            Text(Self.activity(summary))
                .monospacedDigit()
                .accessibilityIdentifier("status.activity")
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

    static func activity(_ summary: QueueSummary) -> String {
        guard summary.running > 0 else { return String(localized: "No active downloads") }
        return String(localized: "\(summary.running) active — \(Format.speed(summary.totalBytesPerSecond))")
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
