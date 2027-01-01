import Foundation
import Testing
@testable import MacDMModels

/// Copied from spec/02 section 1, independently of the implementation.
private let allowed: [JobStatus: Set<JobStatus>] = [
    .queued: [.running, .paused, .waiting],
    .waiting: [.queued, .paused],
    .running: [.paused, .waiting, .processing, .failed, .queued],
    .processing: [.completed, .failed],
    .paused: [.queued],
    .failed: [.queued, .paused, .processing],
    .completed: [.queued],
]

private func job(_ status: JobStatus) -> Job {
    Job(name: "a", sources: [], destinationDirectory: "/tmp", status: status)
}

@Test func S6_transitionTable() {
    for from in JobStatus.allCases {
        for to in JobStatus.allCases {
            let isAllowed = allowed[from]!.contains(to)
            #expect(from.canTransition(to: to) == isAllowed, "\(from) to \(to)")
            if isAllowed {
                var job = job(from)
                let moved = job.transition(to: to)
                #expect(moved)
                #expect(job.status == to)
            }
        }
    }
}

#if DEBUG
@Test func S6_forbiddenTransitionTrapsInDebug() async {
    await #expect(processExitsWith: .failure) {
        var job = Job(name: "a", sources: [], destinationDirectory: "/tmp", status: .completed)
        job.transition(to: .running)
    }
}
#else
@Test func S6_forbiddenTransitionIsIgnoredInRelease() {
    var job = job(.completed)
    let moved = job.transition(to: .running)
    #expect(!moved)
    #expect(job.status == .completed)
}
#endif

@Test func launchRecovery() {
    for status in JobStatus.allCases {
        var job = job(status)
        job.recoverAfterLaunch()
        #expect(job.status == ([.running, .processing, .waiting].contains(status) ? .queued : status))
    }
}

@Test func connectionPolicyIsClamped() {
    #expect(ConnectionPolicy.fixed(0).maximum == 1)
    #expect(ConnectionPolicy.adaptive(max: 500).maximum == 256)
    #expect(ConnectionPolicy.default.maximum == 32)
    #expect(ConnectionPolicy.fixed(12).maximum == 12)
}

@Test func segmentInvariants() throws {
    let good = [Segment(start: 0, end: 10, cursor: 10), Segment(start: 10, end: 30, cursor: 15)]
    try Segment.validate(good, total: 30)
    try Segment.validate([], total: 0)
    try Segment.validate([Segment(start: 0, end: .max)], total: nil)

    func fails(_ segments: [Segment], _ total: Int64?, _ error: SegmentError) {
        #expect(throws: error) { try Segment.validate(segments, total: total) }
    }
    fails([], 5, .empty)
    fails([Segment(start: 1, end: 5)], 5, .doesNotStartAtZero)
    fails(good, 31, .doesNotEndAtTotal)
    fails(good, nil, .doesNotEndAtTotal)
    fails([Segment(start: 0, end: 10), Segment(start: 11, end: 30)], 30, .gap(index: 1))
    fails([Segment(start: 0, end: 10), Segment(start: 9, end: 30)], 30, .overlap(index: 1))
    fails([Segment(start: 0, end: 10, cursor: 11)], 10, .cursorOutOfRange(index: 0))
    fails([Segment(start: 0, end: 10, cursor: -1)], 10, .cursorOutOfRange(index: 0))
    fails([Segment(start: 0, end: .min, cursor: .max)], 10, .cursorOutOfRange(index: 0))
}

@Test func secretsNeverPrintThemselves() {
    let secrets = JobSecrets(cookie: "session=hunter2", authorization: JobSecrets.basic(user: "u", password: "hunter2"))
    let draft = JobDraft(url: URL(string: "https://example.com/a")!, origin: .manual, secrets: secrets)
    var dumped = ""
    dump(draft, to: &dumped)
    for text in ["\(secrets)", String(reflecting: secrets), "\(draft)", dumped] {
        #expect(!text.contains("hunter2") && !text.contains("Basic "))
    }
}

@Test func secretKeyAccountsReverse() {
    let id = UUID()
    let keys: [SecretKey] = SecretKey.all(forJob: id) + [.proxyPassword, .webhookURL, .archivePassword(setID: "ab.cd")]
    for key in keys { #expect(SecretKey(account: key.account) == key) }
    #expect(Set(keys.map(\.account)).count == keys.count)
    for bad in ["", "job.x.cookie", "job.\(id).token", "archive."] { #expect(SecretKey(account: bad) == nil) }
}

@Test func weekdaysAndTimes() {
    // 2026-12-27 is a Sunday.
    var calendar = Calendar(identifier: .gregorian)
    calendar.timeZone = .gmt
    let sunday = MacDMJSON.date(from: "2026-12-27T12:00:00Z")!
    #expect(Weekday(calendarWeekday: calendar.component(.weekday, from: sunday)) == .sunday)
    for day in Weekday.allCases { #expect(Weekday(calendarWeekday: day.calendarWeekday) == day) }
    #expect(Weekday.allCases.shuffled().sorted() == Weekday.allCases)
    #expect(Weekday(calendarWeekday: 0) == nil && Weekday(calendarWeekday: 8) == nil)

    #expect(TimeOfDay(hour: 24, minute: 0) == nil && TimeOfDay(hour: 0, minute: 60) == nil)
    #expect(TimeOfDay(minutesSinceMidnight: -1) == TimeOfDay(hour: 23, minute: 59))
    #expect(TimeOfDay(minutesSinceMidnight: 1441) == TimeOfDay(hour: 0, minute: 1))
}

@Test func appPathsHonourOverrides() {
    let variables = [AppPaths.dataDirectoryVariable: "/tmp/data", AppPaths.hyperDMDirectoryVariable: "/tmp/hdm"]
    let debug = AppPaths.resolve(environment: variables, allowsDataOverride: true)
    #expect(debug.jobsFile.path == "/tmp/data/jobs.json")
    #expect(debug.hyperDMDirectory.path == "/tmp/hdm")
    #expect(Settings(paths: debug).downloadDirectory == "/tmp/data/Downloads")

    let release = AppPaths.resolve(environment: variables, allowsDataOverride: false)
    #expect(release.dataDirectory.path.hasSuffix("/Library/Application Support/MacDM"))
    #expect(release.defaultDownloadDirectory.lastPathComponent == "Downloads")

    let plain = AppPaths.resolve(environment: ["MACDM_DATA_DIR": ""], allowsDataOverride: true)
    #expect(plain.dataDirectory == release.dataDirectory)
    #expect(plain.hyperDMDirectory.path.hasSuffix("/Library/Application Support/com.HyperDM.HDM"))
}

@Test func errorWording() {
    let full = EngineError.insufficientDiskSpace(needed: 10_600_000_000, available: 3_200_000_000)
    #expect(full.message(volumeName: "Macintosh HD").hasPrefix("Not enough space on \"Macintosh HD\". "))
    #expect(full.message().hasPrefix("Not enough space. "))
    #expect(EngineError.drmProtected(system: "Widevine").jobError().message == "This video is copy-protected (Widevine) and can't be downloaded.")
    #expect(EngineError.httpStatus(404, host: "h").jobError().detail == "HTTP 404 from h")
}
