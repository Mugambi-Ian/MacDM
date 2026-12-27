import Foundation
@testable import MacDMImport
import MacDMModels
import MacDMTestSupport
import Synchronization
import Testing

private func item(_ name: String = "a.rar", _ fields: [String: JSONValue] = [:]) -> HyperDMFixture.Download {
    HyperDMFixture.Download(name: name, url: "https://files.example.com/\(name)?key=SECRETKEY", size: 1000, fields: fields)
}

/// Imports one job and returns it with its secrets.
private func imported(_ fields: [String: JSONValue], name: String = "a.rar") async throws -> (job: Job, secrets: JobSecrets, plan: ImportPlan) {
    let fixture = try HyperDMFixture()
    try fixture.write([item(name, fields)])
    let harness = ImportHarness(fixture)
    let plan = try await harness.importer.makePlan()
    try await harness.commit(plan)
    let job = try #require(await harness.inserter.jobs.first)
    return (job, try harness.secrets.jobSecrets(job.id), plan)
}

@Test func jobFieldsAreMapped() async throws {
    let (job, secrets, plan) = try await imported([
        "priority": .int(3), "created_at": .int(1_780_000_000_123), "connections": .int(99), "follows_default": .bool(false),
        "referer": .string("https://example.com/page"), "user_agent": .string("Agent/1"), "cookie": .string("a=b"),
        "authorization": .string("Bearer x"), "expected_sha256": .string(String(repeating: "AB", count: 32)),
        "explicit_name": .bool(true), "auto_category": .bool(false), "category": .string("Videos"), "error": .string("It broke"),
        "headers": .array([.array([.string("X-A"), .string("1")]), .object(["name": .string("X-B"), "value": .string("2")]),
                           .string("X-C: 3"), .string("Range: bytes=0-1"), .string("X-Bad: a\r\nb")]),
    ])
    #expect(job.name == "a.rar" && job.totalBytes == 1000 && job.status == .paused && job.priority == 3)
    #expect(job.sources == [Source(url: URL(string: "https://files.example.com/a.rar?key=SECRETKEY")!)])
    #expect(job.createdAt == Date(timeIntervalSince1970: 1_780_000_000.123).roundedToMilliseconds)
    #expect(job.connectionPolicy == .fixed(32))
    #expect(job.request.referer?.absoluteString == "https://example.com/page" && job.request.userAgent == "Agent/1")
    #expect(job.request.headers == [HTTPHeader(name: "X-A", value: "1"), HTTPHeader(name: "X-B", value: "2"), HTTPHeader(name: "X-C", value: "3")])
    #expect(job.request.hasCookie && job.request.hasAuthorization)
    #expect(secrets == JobSecrets(cookie: "a=b", authorization: "Bearer x"))
    #expect(job.expectedSHA256 == String(repeating: "ab", count: 32))
    #expect(job.explicitName && !job.autoCategory && job.category == .video)
    #expect(job.lastError?.code == "imported" && job.lastError?.message == "It broke")
    #expect(job.origin == .hyperDM(adopted: false))
    #expect(plan.jobs[0].warnings.count == 2)
}

@Test func missingAndDamagedJobFields() async throws {
    let (job, secrets, plan) = try await imported([
        "id": .string("17"), "size": .int(-1), "follows_default": .null, "connections": .null, "created_at": .int(-5),
        "category": .string("mystery"), "expected_sha256": .string("abc"), "priority": .string("high"), "cookie": .int(5),
        "url": .string("https://user:p%40ss@files.example.com/a.zip"), "name": .string("../b/c.zip"), "dest": .string("relative"),
        "headers": .array([.string("Cookie: c=d")]), "colour": .string("red"), "account_password": .string("hunter2"),
    ])
    #expect(job.totalBytes == nil && job.connectionPolicy == .default && job.priority == 0 && job.expectedSHA256 == nil)
    #expect(job.name == "-b-c.zip" && job.category == .archives)
    #expect(job.primaryURL?.absoluteString == "https://files.example.com/a.zip")
    #expect(secrets == JobSecrets(cookie: "c=d", authorization: JobSecrets.basic(user: "user", password: "p@ss")))
    #expect(job.destinationDirectory.hasPrefix("/") && abs(job.createdAt.timeIntervalSinceNow) < 60)
    #expect(plan.unmapped["jobs.\(job.id.uuidString).colour"] == .string("red"))
    #expect(plan.unmapped["jobs.\(job.id.uuidString).priority"] == .string("high"))
    // Neither a mistyped cookie nor a password may reach the unmapped file.
    #expect(!plan.unmapped.keys.contains { $0.hasSuffix(".cookie") || $0.hasSuffix(".account_password") })
}

@Test func statusMapping() async throws {
    let fixture = try HyperDMFixture()
    func with(_ name: String, _ kind: String, _ more: [String: JSONValue] = [:]) -> HyperDMFixture.Download {
        item(name, more.merging(["status": .object(["kind": .string(kind)])]) { $1 })
    }
    let downloads = [
        with("q.rar", "queued"), with("r.rar", "running"), with("p.rar", "paused"), with("done.rar", "done"),
        with("gone.rar", "completed"), with("short.rar", "finished"), with("f.rar", "failed", ["error": .string("404")]),
        with("ftp.rar", "queued", ["url": .string("ftp://example.com/x")]),
    ]
    try fixture.write(downloads)
    try Data(count: 1000).write(to: fixture.destination.appending(path: "done.rar"))
    try Data(count: 999).write(to: fixture.destination.appending(path: "short.rar"))
    let harness = ImportHarness(fixture)
    let report = try await harness.run()
    #expect(report.jobs.map(\.result) == [.imported, .imported, .imported, .imported, .skipped, .skipped, .imported, .skipped])
    #expect(report.jobs.last?.reason == "The address is not http or https")
    let jobs = await harness.inserter.jobs
    #expect(jobs.map(\.status) == [.paused, .paused, .paused, .completed, .failed])
    #expect(jobs.map(\.queueIndex) == [0, 1, 2, 3, 4])
    #expect(jobs[3].finalPath == fixture.destinationPath + "/done.rar" && jobs[3].receivedBytes == 1000 && jobs[3].completedAt != nil)
    #expect(jobs[4].lastError?.message == "404")
}

@Test func settingsMapping() async throws {
    let fixture = try HyperDMFixture()
    try fixture.write([], settings: [
        "global_limit_bps": .int(2_000_000), "duplicate": .string("sideways"), "after_done": .string("shutdown"),
        "proxy": .string("socks5://me:pw@127.0.0.1:1080"), "proxy_bypass": .string("localhost, *.local"),
        "windows_local_time": .bool(false), "max_running_jobs": .string("lots"),
        "rss_feeds": .array([.string("https://example.com/feed.xml"), .object(["url": .string("https://example.com/b.xml"), "x": .int(1)]), .int(4)]),
    ], extra: ["extensions": .object(["allowed": .array([.string("example.com")]), "blocked": .array([.int(1)])])])
    let harness = ImportHarness(fixture)
    let report = try await harness.run()
    let settings = await harness.settings.settings
    #expect(settings.downloadDirectory == fixture.destinationPath && settings.adaptiveStart == 12)
    #expect(settings.maxRunningJobs == 3 && settings.connectTimeout == 5 && settings.readIdleTimeout == 45)
    #expect(settings.globalLimit == 2_000_000 && !settings.limitEnabled)
    #expect(settings.duplicatePolicy == .number && settings.afterAllDownloads == .none)
    #expect(settings.compactRows && !settings.clipboardWatch && settings.sortIntoCategoryFolders && settings.autoExtract)
    #expect(settings.userAgent == Settings().userAgent)
    #expect(settings.proxy == "socks5://me@127.0.0.1:1080" && settings.proxyBypass == ["localhost", "*.local"])
    #expect(try harness.secrets.get(.proxyPassword) == "pw")
    #expect(settings.feeds.map(\.url.absoluteString) == ["https://example.com/feed.xml", "https://example.com/b.xml"])
    #expect(settings.feeds.allSatisfy { !$0.enabled })
    #expect(settings.captureAllowedSites == ["example.com"] && settings.captureBlockedSites == [])
    let warnings = try #require(report.warnings).joined(separator: "\n")
    for text in ["unit assumed", "It is switched off", "shutdown", "UTC", "max_running_jobs", "1 feeds"] { #expect(warnings.contains(text), "\(text)") }
    #expect(report.unmappedKeys == ["extensions.blocked", "settings.max_running_jobs", "settings.p2p_enabled", "settings.p2p_port", "settings.rss_feeds"])
    #expect(Set(["theme", "locale", "telemetry", "user_agent"]).isSubset(of: report.settingsSkipped))
}

@Test func I15_unknownShapes() async throws {
    let fixture = try HyperDMFixture()
    let odd = item("odd.rar", ["status": .object(["kind": .string("hibernating"), "since": .int(5)]),
                               "headers": .object(["Cookie": .string("HEADERSECRET")])])
    try fixture.write([odd], settings: ["speed_profiles": .array([.object(["name": .string("Night"), "bps": .int(5)])])])
    let harness = ImportHarness(fixture)
    let report = try await harness.run()
    let entry = try #require(report.entry(odd.id))
    #expect(entry.result == .imported)
    #expect(entry.warnings?.contains { $0.contains("hibernating") } == true)
    #expect(entry.warnings?.contains { $0.contains("headers") } == true)
    #expect(await harness.inserter.jobs.first?.status == .paused)
    #expect(report.warnings?.contains { $0.contains("speed_profiles") } == true)

    let data = try Data(contentsOf: fixture.paths.importUnmappedFile)
    let unmapped = try #require(try MacDMJSON.decoder().decode(JSONValue.self, from: data).objectValue)
    #expect(unmapped["settings.speed_profiles"] == .array([.object(["name": .string("Night"), "bps": .int(5)])]))
    #expect(unmapped["jobs.\(odd.id.uuidString).status.since"] == .int(5))
    #expect(unmapped["jobs.\(odd.id.uuidString).headers"] != nil)
    #expect(!String(decoding: data, as: UTF8.self).contains("HEADERSECRET"))
    #expect(report.unmappedKeys == unmapped.keys.sorted())
    #expect(await harness.importer.lastReport() == report)
}

@Test func I16_noLicenceValueSurvives() async throws {
    let fixture = try HyperDMFixture()
    let marker = "LICENCEVALUE"
    let secret = JSONValue.string(marker)
    let job = item("a.rar", ["cookie": .string("sid=COOKIEVALUE"), "license_key": secret, "download_token": secret,
                             "extra": .object(["License": secret, "inner": .array([.object(["my_secret": secret])])])])
    try fixture.write([job], settings: [
        "license": .object(["key": secret]), "license_device_id": secret, "license_device_secret": secret,
        "license_device_machine": secret, "p2p_pairing_token": secret,
        "cloud_storages": .array([.object(["kind": .string("s3"), "secret_key": secret, "password": secret])]),
    ], extra: ["usage": .object(["id": secret]), "sales": .object(["id": secret]), "license_cache": secret])
    let harness = ImportHarness(fixture)
    let report = try await harness.run()

    // The stores are in memory, so write what they hold the way the real ones do.
    let encoder = MacDMJSON.encoder()
    try encoder.encode(JobsDocument(jobs: await harness.inserter.jobs)).write(to: fixture.paths.jobsFile)
    try encoder.encode(await harness.settings.settings).write(to: fixture.paths.settingsFile)
    let files = try #require(FileManager.default.enumerator(at: fixture.paths.dataDirectory, includingPropertiesForKeys: nil))
        .compactMap { $0 as? URL }.filter { !$0.hasDirectoryPath }
    #expect(files.count == 4)
    for file in files {
        let text = String(decoding: try Data(contentsOf: file), as: UTF8.self)
        #expect(!text.contains(marker), "\(file.lastPathComponent)")
        #expect(!text.contains("COOKIEVALUE"), "\(file.lastPathComponent)")
        if file == fixture.paths.importReportFile { #expect(!text.contains("http") && !text.contains("SECRETKEY")) }
    }
    #expect(report.unmappedKeys.contains("settings.cloud_storages"))
    #expect(!report.settingsSkipped.contains { $0.contains("license") })
}

@Test func I17_repeatImport() async throws {
    let fixture = try HyperDMFixture()
    let size = 32 * HyperDMFixture.mebibyte
    let adopted = HyperDMFixture.Download(name: "a.bin", url: "https://files.example.com/a.bin", size: size,
                                          segments: HyperDMFixture.segments(total: size, count: 4, progress: 2 * HyperDMFixture.mebibyte))
    let plain = item("b.rar")
    try fixture.write([adopted, plain])
    let harness = ImportHarness(fixture)
    try await harness.run()
    let jobs = await harness.inserter.jobs
    let files = try harness.ownFiles
    try await harness.settings.update { $0.maxRunningJobs = 9 }

    // The same address under a new id is still the same download.
    var renamed = plain
    renamed.id = UUID()
    try fixture.writeState([adopted, renamed])
    let report = try await harness.run()
    #expect(report.jobs.map(\.result) == [.skipped, .skipped])
    #expect(report.settingsImported == 0)
    #expect(await harness.inserter.jobs == jobs)
    #expect(try harness.ownFiles == files)
    #expect(await harness.settings.settings.maxRunningJobs == 9)

    try await harness.run(ImportOptions(replaceExistingSettings: true))
    #expect(await harness.settings.settings.maxRunningJobs == 5)
}

/// Another writer, such as the feeds, is not undone by an import that was planned earlier.
@Test func settingsChangedAfterThePreviewAreKept() async throws {
    let fixture = try HyperDMFixture()
    try fixture.write([], settings: ["max_running_jobs": .int(7)])
    let harness = ImportHarness(fixture)
    let plan = try await harness.importer.makePlan()
    let feed = Feed(url: URL(string: "https://feeds.example.com/a")!)
    try await harness.settings.update { $0.feeds = [feed] }
    for await _ in await harness.importer.commit(plan, options: ImportOptions()) {}
    #expect(await harness.settings.settings.feeds == [feed])
    #expect(await harness.settings.settings.maxRunningJobs == 7)
}

@Test func I17_repeatsInsideOneFile() async throws {
    let fixture = try HyperDMFixture()
    let first = item("a.rar")
    var sameAddress = first, sameID = item("b.rar")
    sameAddress.id = UUID()
    sameID.id = first.id
    try fixture.write([first, sameAddress, sameID])
    let harness = ImportHarness(fixture)
    #expect(try await harness.run().jobs.map(\.result) == [.imported, .skipped, .imported])
    #expect(Set(await harness.inserter.jobs.map(\.id)).count == 2)
}

@Test func I18_commandAndWebhookArriveDisabled() async throws {
    let fixture = try HyperDMFixture()
    try fixture.write([], settings: ["post_download_command": .string("echo done"), "webhook_url": .string("https://example.com/hook/abc")])
    let harness = ImportHarness(fixture)
    try await harness.run()
    let settings = await harness.settings.settings
    #expect(settings.postCommand == PostCommand(text: "echo done", enabled: false))
    #expect(settings.webhook == Webhook(enabled: false, hasURL: true))
    #expect(try harness.secrets.get(.webhookURL) == "https://example.com/hook/abc")
}

// MARK: Reading and saving

@Test func unreadableStateFiles() async throws {
    let fixture = try HyperDMFixture()
    let harness = ImportHarness(fixture)
    #expect(!harness.importer.isAvailable)
    await #expect(throws: ImportError.notFound) { try await harness.importer.makePlan() }
    for text in ["", "{\"jobs\": [", "[]"] {
        try Data(text.utf8).write(to: fixture.stateFile)
        #expect(harness.importer.isAvailable)
        await #expect(throws: ImportError.self) { try await harness.importer.makePlan() }
    }
    try Data("{\"jobs\": [4, {}]}".utf8).write(to: fixture.stateFile)
    let plan = try await harness.importer.makePlan()
    #expect(plan.jobs.count == 1 && plan.warnings.count == 2)
    #expect(await harness.importer.lastReport() == nil)
}

@Test func halfWrittenStateFileIsReadAgain() async throws {
    let fixture = try HyperDMFixture()
    try fixture.write([item()])
    let complete = try Data(contentsOf: fixture.stateFile)
    try complete.prefix(50).write(to: fixture.stateFile)
    let waits = Mutex<[Duration]>([])
    let harness = ImportHarness(fixture) { hooks in
        hooks.sleep = { duration in
            let count = waits.withLock { $0.append(duration); return $0.count }
            if count == 3 { try complete.write(to: fixture.stateFile) }
        }
    }
    #expect(try await harness.importer.makePlan().jobs.count == 1)
    #expect(waits.withLock { $0 } == Array(repeating: .milliseconds(200), count: 3))
}

/// Fails on the authorization value, after the cookie has been stored.
private final class BrokenSecretStore: SecretStoring {
    let inner = MemorySecretStore()
    func get(_ key: SecretKey) throws -> String? { try inner.get(key) }
    func set(_ value: String?, for key: SecretKey) throws {
        if case .jobAuthorization = key, value != nil { throw CocoaError(.fileWriteNoPermission) }
        try inner.set(value, for: key)
    }
    func removeAll(forJob id: Job.ID) throws { try inner.removeAll(forJob: id) }
}

@Test func failedSecretsLeaveNothingBehind() async throws {
    let fixture = try HyperDMFixture()
    let job = item("a.rar", ["cookie": .string("a=b"), "authorization": .string("Bearer x")])
    try fixture.write([job])
    let store = BrokenSecretStore()
    let harness = ImportHarness(fixture, secrets: store)
    let before = await harness.settings.settings
    var last: ImportEvent?
    for await event in await harness.importer.commit(try await harness.importer.makePlan(), options: ImportOptions()) { last = event }
    guard case .failed = last else { Issue.record("should have failed"); return }
    #expect(try store.get(.jobCookie(job.id)) == nil)
    #expect(await harness.inserter.jobs.isEmpty)
    #expect(await harness.settings.settings == before)
    #expect(await harness.importer.lastReport() == nil)
}
