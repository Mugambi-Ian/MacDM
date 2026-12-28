import Foundation
import MacDMModels
import Observation

/// Where MacDM's releases are published (spec/05 section 16).
enum Releases {
    /// GitHub's answer for the newest release that is neither a draft nor a pre-release.
    static let latest = URL(string: "https://api.github.com/repos/Mugambi-Ian/MacDM/releases/latest")!
    /// The page a person reads.
    static let page = URL(string: "https://github.com/Mugambi-Ian/MacDM/releases/latest")!
    static let pagePrefix = "https://github.com/Mugambi-Ian/MacDM/releases/"
}

enum UpdateError: Error { case unavailable, unreadable, off }

/// The one request the update check makes. It carries nothing about the owner or the downloads.
protocol ReleaseFetching: Sendable {
    func latest() async throws -> Data
}

struct GitHubReleases: ReleaseFetching {
    func latest() async throws -> Data {
        var request = URLRequest(url: Releases.latest, timeoutInterval: 20)
        request.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        request.setValue("MacDM", forHTTPHeaderField: "User-Agent")
        // No cookies and no cache: nothing of an earlier check goes with a later one.
        let session = URLSession(configuration: .ephemeral)
        defer { session.finishTasksAndInvalidate() }
        let (data, response) = try await session.data(for: request)
        guard (response as? HTTPURLResponse)?.statusCode == 200 else { throw UpdateError.unavailable }
        return data
    }
}

/// With the system hooks off, and in tests: nothing is asked of anybody.
struct InertReleases: ReleaseFetching {
    func latest() async throws -> Data { throw UpdateError.off }
}

/// A version as releases are numbered: `1.0`, `v1.2.3`. Anything else is not a version.
struct AppVersion: Comparable, Equatable {
    let parts: [Int]

    init?(_ text: String) {
        let trimmed = text.trimmingCharacters(in: .whitespaces)
        let digits = trimmed.hasPrefix("v") || trimmed.hasPrefix("V") ? String(trimmed.dropFirst()) : trimmed
        let pieces = digits.split(separator: ".", omittingEmptySubsequences: false)
        guard !pieces.isEmpty, pieces.count <= 4 else { return nil }
        var numbers: [Int] = []
        for piece in pieces {
            guard !piece.isEmpty, piece.count <= 6, piece.allSatisfy(\.isASCII), piece.allSatisfy(\.isNumber),
                  let number = Int(piece) else { return nil }
            numbers.append(number)
        }
        // 1.0 and 1.0.0 are one version.
        while numbers.count > 1, numbers.last == 0 { numbers.removeLast() }
        parts = numbers
    }

    static func < (first: AppVersion, second: AppVersion) -> Bool {
        for index in 0..<max(first.parts.count, second.parts.count) {
            let (a, b) = (index < first.parts.count ? first.parts[index] : 0, index < second.parts.count ? second.parts[index] : 0)
            if a != b { return a < b }
        }
        return false
    }
}

struct Release: Equatable {
    /// As the tag has it, without the `v`.
    var version: String
    var page: URL

    /// nil when the answer names no version.
    init?(json: Data) {
        struct Answer: Decodable {
            var tag_name: String
            var html_url: String?
        }
        guard let answer = try? JSONDecoder().decode(Answer.self, from: json), AppVersion(answer.tag_name) != nil else { return nil }
        let tag = answer.tag_name.trimmingCharacters(in: .whitespaces)
        version = tag.hasPrefix("v") || tag.hasPrefix("V") ? String(tag.dropFirst()) : tag
        // Only a page of MacDM's own releases is ever opened, whatever the answer says.
        if let text = answer.html_url, text.hasPrefix(Releases.pagePrefix), let url = URL(string: text) {
            page = url
        } else {
            page = Releases.page
        }
    }
}

/// What the owner is told about a check.
enum UpdateNotice: Equatable {
    case available(version: String, current: String, page: URL)
    case current(String)
    case failed

    var title: String {
        switch self {
        case .available(let version, _, _): String(localized: "MacDM \(version) is available")
        case .current: String(localized: "MacDM is up to date")
        case .failed: String(localized: "MacDM could not check for a new version")
        }
    }

    var detail: String {
        switch self {
        case .available(_, let current, _):
            String(localized: "You have \(current). The release page has the download and what changed.")
        case .current(let current): String(localized: "\(current) is the newest version.")
        case .failed: String(localized: "Check your internet connection, then try again.")
        }
    }
}

/// What the check remembers between launches.
struct UpdateMemory {
    var lastCheck: () -> Date?
    var setLastCheck: (Date) -> Void
    /// The version the owner has been told about, so that one release is announced once.
    var announced: () -> String?
    var setAnnounced: (String) -> Void

    static func stored(in defaults: UserDefaults) -> UpdateMemory {
        UpdateMemory(
            lastCheck: { defaults.object(forKey: "updates.lastCheck") as? Date },
            setLastCheck: { defaults.set($0, forKey: "updates.lastCheck") },
            announced: { defaults.string(forKey: "updates.announced") },
            setAnnounced: { defaults.set($0, forKey: "updates.announced") })
    }

    /// For this run only.
    @MainActor static func inMemory() -> UpdateMemory {
        final class Box {
            var last: Date?
            var version: String?
        }
        let box = Box()
        return UpdateMemory(lastCheck: { box.last }, setLastCheck: { box.last = $0 },
                            announced: { box.version }, setAnnounced: { box.version = $0 })
    }
}

/// Looks for a newer release: when the owner asks, and once a day if the owner turned that on
/// (spec/05 section 16). It only tells; nothing is downloaded or installed.
@MainActor
final class UpdateChecker {
    static let firstDelay: Duration = .seconds(30)
    static let interval: TimeInterval = 24 * 60 * 60
    /// How often the loop looks whether a check is due, and so how soon a failed one is tried again.
    static let pace: Duration = .seconds(60 * 60)

    private let releases: any ReleaseFetching
    private let clock: DesktopClock
    private let memory: UpdateMemory
    private let current: String
    private let isOn: () -> Bool
    private let present: (UpdateNotice) -> Void
    private var loop: Task<Void, Never>?
    private var isChecking = false

    init(releases: any ReleaseFetching, clock: DesktopClock, memory: UpdateMemory, current: String,
         isOn: @escaping () -> Bool, present: @escaping (UpdateNotice) -> Void) {
        self.releases = releases
        self.clock = clock
        self.memory = memory
        self.current = current
        self.isOn = isOn
        self.present = present
    }

    func start() {
        guard loop == nil else { return }
        loop = Task { [weak self, clock] in
            // Not in the way of the launch.
            await clock.sleep(Self.firstDelay)
            while !Task.isCancelled {
                await self?.checkIfDue()
                await clock.sleep(Self.pace)
            }
        }
    }

    func stop() {
        loop?.cancel()
        loop = nil
    }

    private var isDue: Bool {
        guard let last = memory.lastCheck() else { return true }
        // A date from the future is a changed clock.
        let since = clock.now().timeIntervalSince(last)
        return since >= Self.interval || since < 0
    }

    func checkIfDue() async {
        guard isOn(), isDue else { return }
        await check(manual: false)
    }

    /// `manual`: the owner asked, and is told the outcome whatever it is. Otherwise only a newer
    /// version is told, and each one once.
    func check(manual: Bool) async {
        guard !isChecking else { return }
        isChecking = true
        defer { isChecking = false }
        guard let data = try? await releases.latest(), let release = Release(json: data) else {
            if manual { present(.failed) }
            return
        }
        memory.setLastCheck(clock.now())
        guard let latest = AppVersion(release.version), let mine = AppVersion(current), latest > mine else {
            if manual { present(.current(current)) }
            return
        }
        guard manual || memory.announced() != release.version else { return }
        memory.setAnnounced(release.version)
        present(.available(version: release.version, current: current, page: release.page))
    }
}
