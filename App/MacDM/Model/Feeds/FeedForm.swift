import Foundation
import MacDMFeeds
import MacDMModels
import Observation

/// The add and edit sheet's values (spec/10 section 5.3).
@Observable @MainActor
final class FeedForm: Identifiable {
    enum Test: Equatable {
        case idle, checking
        case passed(title: String, count: Int)
        case failed(String)
    }

    static let intervals = [5, 15, 30, 60, 6 * 60, 24 * 60]
    static let defaultNewest = 3
    private static let megabyte = 1_000_000.0

    let id = UUID()
    let isNew: Bool
    private let original: Feed?

    var link: String
    var title = ""
    var interval = 30
    var autoDownload = true
    var downloadExisting = false
    var newest = FeedForm.defaultNewest
    var limitsEachCheck = false
    var keepLatest = FeedForm.defaultNewest
    var include: [String] = []
    var exclude: [String] = []
    var minimumMegabytes: Double?
    var maximumMegabytes: Double?
    var directory: String?
    var subfolder = true
    var category: Category?
    var startPaused = false
    var test = Test.idle

    init(adding link: URL?) {
        isNew = true
        original = nil
        self.link = link?.absoluteString ?? ""
    }

    init(editing feed: Feed) {
        isNew = false
        original = feed
        link = feed.url.absoluteString
        title = feed.title
        interval = feed.intervalMinutes
        autoDownload = feed.autoDownload
        limitsEachCheck = feed.keepLatest != nil
        keepLatest = feed.keepLatest ?? Self.defaultNewest
        include = feed.include
        exclude = feed.exclude
        minimumMegabytes = feed.minimumSize.map { Double($0) / Self.megabyte }
        maximumMegabytes = feed.maximumSize.map { Double($0) / Self.megabyte }
        directory = feed.destinationDirectory
        subfolder = feed.subfolderPerFeed
        category = feed.category
        startPaused = feed.startPaused
    }

    /// nil until the link is a web address.
    var url: URL? {
        guard let url = URL(string: link.trimmingCharacters(in: .whitespacesAndNewlines)), url.isWebURL else { return nil }
        return url
    }

    var intervalChoices: [Int] { Self.intervals.contains(interval) ? Self.intervals : (Self.intervals + [interval]).sorted() }

    var invalidExpressions: [String] {
        (include + exclude).filter { FeedFilter($0)?.isValid == false }
    }

    var canSave: Bool { url != nil && invalidExpressions.isEmpty && test != .checking }

    var feed: Feed? {
        guard let url else { return nil }
        var feed = original ?? Feed(url: url)
        feed.url = url
        feed.title = title.trimmingCharacters(in: .whitespacesAndNewlines)
        feed.intervalMinutes = interval
        feed.autoDownload = autoDownload
        feed.keepLatest = limitsEachCheck ? max(1, keepLatest) : nil
        feed.include = include
        feed.exclude = exclude
        feed.minimumSize = Self.bytes(minimumMegabytes)
        feed.maximumSize = Self.bytes(maximumMegabytes)
        feed.destinationDirectory = directory
        feed.subfolderPerFeed = subfolder
        feed.category = category
        feed.startPaused = startPaused
        return feed
    }

    private static func bytes(_ megabytes: Double?) -> Int64? {
        guard let megabytes, megabytes.isFinite, megabytes > 0, megabytes < 1e12 else { return nil }
        return Int64(megabytes * megabyte)
    }

    /// The test fetch: shows the feed's title and how many items it has.
    func check(with controller: FeedController) async {
        guard let url else {
            test = .idle
            return
        }
        test = .checking
        do {
            let parsed = try await controller.preview(url)
            guard url == self.url else { return }
            test = .passed(title: parsed.title, count: parsed.items.count)
        } catch {
            if url == self.url { test = .failed(Self.message(for: error)) }
        }
    }

    static func message(for error: any Error) -> String {
        switch error as? FeedError {
        case .notAFeed: String(localized: "This link is not an RSS or Atom feed.")
        case .tooLarge: String(localized: "The feed is larger than 10 MB.")
        case .malformed(let why): String(localized: "The feed could not be read: \(why).")
        case .httpStatus(let status): String(localized: "The server answered with status \(status).")
        case .nearerAddress: String(localized: "The server redirects to an address on your network or this Mac. Enter that address instead.")
        case .network, nil: String(localized: "The server could not be reached.")
        }
    }
}
