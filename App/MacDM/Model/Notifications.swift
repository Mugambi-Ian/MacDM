import Foundation
import MacDMModels

enum NotificationAction: String, CaseIterable, Sendable {
    case showInFinder, open, retry, showInApp, download, ignore, cancel

    var title: String {
        switch self {
        case .showInFinder: String(localized: "Show in Finder")
        case .open: String(localized: "Open")
        case .retry: String(localized: "Retry")
        case .showInApp: String(localized: "Show in MacDM")
        case .download: String(localized: "Download")
        case .ignore: String(localized: "Ignore")
        case .cancel: String(localized: "Cancel")
        }
    }
}

/// One kind of notification and the buttons it carries (spec/06 section 3).
enum NotificationCategory: String, CaseIterable, Sendable {
    case completed, failed, showInApp, clipboardOffer, extracted, sleepCountdown, plain

    var actions: [NotificationAction] {
        switch self {
        case .completed: [.showInFinder, .open]
        case .failed: [.retry, .showInApp]
        case .showInApp: [.showInApp]
        case .clipboardOffer: [.download, .ignore]
        case .extracted: [.showInFinder]
        case .sleepCountdown: [.cancel]
        case .plain: []
        }
    }
}

struct NotificationMessage: Equatable, Sendable {
    var identifier: String
    var title: String
    var body: String
    var category: NotificationCategory
    var jobID: Job.ID?
    var path: String?
    var offerID: UUID?
    var sound = false
}

enum NotificationAuthorization: Equatable, Sendable { case notDetermined, denied, authorized }

/// The part of `UNUserNotificationCenter` the app uses.
@MainActor
protocol NotificationCentre: AnyObject {
    func authorization() async -> NotificationAuthorization
    func requestAuthorization() async -> Bool
    func add(_ message: NotificationMessage) async
    func remove(_ identifiers: [String])
}

final class InertNotificationCentre: NotificationCentre {
    func authorization() async -> NotificationAuthorization { .notDetermined }
    func requestAuthorization() async -> Bool { false }
    func add(_ message: NotificationMessage) async {}
    func remove(_ identifiers: [String]) {}
}

/// Decides what is posted, when, and in which words.
@MainActor
final class NotificationService {
    static let coalescingWindow = Duration.seconds(5)
    static let coalescingThreshold = 3
    static let summaryID = "completed-summary"
    static let allDoneID = "all-done"
    static let offerID = "clipboard-offer"
    static let sleepID = "after-all"

    private let centre: any NotificationCentre
    private let clock: DesktopClock
    private let settings: () -> Settings
    var mainWindowIsKey: () -> Bool = { false }
    private var completions: [Job] = []
    private var allDone: (count: Int, bytes: Int64)?
    private var windowOpen = false
    private var request: Task<Bool, Never>?
    private var tail: Task<Void, Never>?

    init(centre: any NotificationCentre, clock: DesktopClock, settings: @escaping () -> Settings) {
        self.centre = centre
        self.clock = clock
        self.settings = settings
    }

    func authorization() async -> NotificationAuthorization { await centre.authorization() }

    /// Completions are held for the window so that a burst becomes one notification.
    func jobCompleted(_ job: Job) {
        completions.append(job)
        guard !windowOpen else { return }
        windowOpen = true
        Task { [weak self, clock] in
            await clock.sleep(Self.coalescingWindow)
            self?.flush()
        }
    }

    func jobFailed(_ job: Job) {
        let id = job.id.uuidString
        if job.lastError?.code == "linkExpired" {
            post(NotificationMessage(
                identifier: id, title: String(localized: "Link Expired"),
                body: String(localized: "\(job.name). Choose Update Link."), category: .showInApp, jobID: job.id),
                 isFailure: true)
        } else if settings().notifyOnFailure {
            let reason = job.lastError.map { Self.hostsOnly($0.message) }
            post(NotificationMessage(
                identifier: id, title: String(localized: "Download Failed"),
                body: [job.name, reason].compactMap(\.self).joined(separator: "\n"), category: .failed,
                jobID: job.id), isFailure: true)
        }
    }

    func queueEmptied(count: Int, bytes: Int64) {
        allDone = (count, bytes)
        if !windowOpen { flushAllDone() }
    }

    func flush() {
        windowOpen = false
        let jobs = completions
        completions = []
        if settings().notifyOnComplete {
            if jobs.count > Self.coalescingThreshold {
                post(NotificationMessage(
                    identifier: Self.summaryID, title: String(localized: "\(jobs.count) downloads complete"),
                    body: Format.bytes(Self.bytes(jobs)), category: .showInApp))
            } else {
                for job in jobs {
                    let size = job.totalBytes ?? job.receivedBytes
                    post(NotificationMessage(
                        identifier: job.id.uuidString, title: String(localized: "Download Complete"),
                        body: "\(job.name)\n\(Format.bytes(size))", category: .completed, jobID: job.id,
                        path: job.finalPath))
                }
            }
        }
        flushAllDone()
    }

    private func flushAllDone() {
        guard let done = allDone else { return }
        allDone = nil
        guard settings().notifyWhenAllDone else { return }
        let total = Format.bytes(done.bytes)
        post(NotificationMessage(
            identifier: Self.allDoneID, title: String(localized: "All Downloads Finished"),
            body: done.count == 1 ? String(localized: "1 download, \(total)")
                : String(localized: "\(done.count) downloads, \(total)"),
            category: .showInApp))
    }

    static func bytes(_ jobs: [Job]) -> Int64 {
        jobs.reduce(0) { sum, job in
            let (total, overflow) = sum.addingReportingOverflow(max(0, job.totalBytes ?? job.receivedBytes))
            return overflow ? Int64.max : total
        }
    }

    /// Only the host: a link's path and query can carry tokens (spec/06 section 3).
    func offer(_ offer: ClipboardWatcher.Pending) {
        let url = offer.offer.url
        let body = url.scheme?.lowercased() == "magnet" ? String(localized: "Magnet link") : url.host() ?? ""
        post(NotificationMessage(
            identifier: Self.offerID, title: String(localized: "Download \(offer.offer.fileName)?"), body: body,
            category: .clipboardOffer, offerID: offer.offer.id))
    }

    func clearOffer() {
        remove(Self.offerID)
    }

    func addedFromClipboard(_ name: String, jobID: Job.ID) {
        post(NotificationMessage(
            identifier: jobID.uuidString, title: String(localized: "Added from clipboard: \(name)"), body: "",
            category: .showInApp, jobID: jobID))
    }

    /// For the extraction stage (WP22). `folder` is the path of the folder that was made.
    func extracted(folder: String, setID: String) {
        guard settings().notifyOnComplete else { return }
        post(NotificationMessage(
            identifier: setID, title: String(localized: "Extracted"),
            body: URL(filePath: folder).lastPathComponent, category: .extracted, path: folder))
    }

    /// Counts as a failed download in the settings.
    func watchFolderFailed(_ notice: WatchFolderNotice) {
        guard settings().notifyOnFailure else { return }
        post(NotificationMessage(
            identifier: "watch-folder-\(notice.fileName ?? "")",
            title: notice.fileName == nil ? notice.title : String(localized: "Torrent Not Added"),
            body: [notice.fileName, notice.message].compactMap(\.self).joined(separator: "\n"), category: .showInApp), isFailure: true)
    }

    /// The download is complete, but not what the owner wanted of it. Counts as a failure in the settings.
    func extractionFailed(_ problem: String, setID: String, jobID: Job.ID) {
        guard settings().notifyOnFailure else { return }
        post(NotificationMessage(
            identifier: setID, title: String(localized: "Archive Not Extracted"), body: Self.hostsOnly(problem),
            category: .showInApp, jobID: jobID), isFailure: true)
    }

    /// For the after-all stage (WP23). Always shown, even with the window in front.
    func sleepCountdown(_ action: AfterAll = .sleep) {
        let title = switch action {
        case .shutDown: String(localized: "Mac will shut down in 60 seconds")
        case .quit: String(localized: "MacDM will quit in 10 seconds")
        case .sleep, .none: String(localized: "Mac will sleep in 60 seconds")
        }
        post(NotificationMessage(
            identifier: Self.sleepID, title: title, body: "",
            category: .sleepCountdown), isFailure: true)
    }

    func cancelSleepCountdown() {
        remove(Self.sleepID)
    }

    static func hostsOnly(_ text: String) -> String {
        URLExtraction.links(in: text).reduce(text) { result, url in
            result.replacingOccurrences(of: url.absoluteString,
                                        with: TorrentLink.isMagnet(url) ? String(localized: "magnet link") : url.host() ?? "")
        }
    }

    // MARK: Delivery

    /// Posting and removing run one after another, so that a removal cannot overtake its post.
    private func enqueue(_ work: @escaping @MainActor () async -> Void) {
        let previous = tail
        tail = Task {
            await previous?.value
            await work()
        }
    }

    /// Waits for everything posted so far.
    func settle() async { await tail?.value }

    private func remove(_ identifier: String) {
        enqueue { [centre] in centre.remove([identifier]) }
    }

    private func post(_ message: NotificationMessage, isFailure: Bool = false) {
        guard isFailure || !mainWindowIsKey() else { return }
        var message = message
        message.sound = settings().playSound
        enqueue { [weak self, centre] in
            guard await self?.authorized() == true else { return }
            await centre.add(message)
        }
    }

    /// Asks the first time something is about to be posted, never at launch, and never again once
    /// denied.
    private func authorized() async -> Bool {
        switch await centre.authorization() {
        case .authorized: return true
        case .denied: return false
        case .notDetermined:
            if let request { return await request.value }
            let task = Task { [centre] in await centre.requestAuthorization() }
            request = task
            return await task.value
        }
    }
}
