import Foundation
import MacDMModels
import MacDMTestSupport
import Synchronization
import Testing
@testable import MacDMPost

private final class ActionSystem: SystemActions {
    private let log = Mutex<[String]>([])
    var calls: [String] { log.withLock { $0 } }
    private func note(_ call: String) { log.withLock { $0.append(call) } }
    func open(_ file: URL) async { note("open \(file.lastPathComponent)") }
    func reveal(_ files: [URL]) async { note("reveal \(files.map(\.lastPathComponent).joined())") }
    func moveToTrash(_ item: URL) async throws {}
    func downloadFinished(_ file: URL) async {}
    func sleep() async throws {}
    func shutDown() async throws {}
    func quit() async {}
}

/// Commands run only in here, and read no start-up file of the owner's.
private struct ActionWorld {
    let temporary: TemporaryDirectory
    let folder: URL
    let system = ActionSystem()
    let secrets = MemorySecretStore()
    var settings: Settings
    var clock: any Clock<Duration> = ContinuousClock()

    init(command: String? = nil) throws {
        temporary = try TemporaryDirectory()
        folder = temporary.url.appending(path: "files", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        settings = Settings(paths: temporary.paths)
        if let command { settings.postCommand = PostCommand(text: command, enabled: true) }
    }

    var runner: PostCommandRunner {
        PostCommandRunner(clock: clock, baseEnvironment: [
            "PATH": "/usr/bin:/bin", "HOME": temporary.url.path(percentEncoded: false),
            "ZDOTDIR": temporary.url.path(percentEncoded: false), "MACDM_STALE": "old",
        ])
    }

    var actions: PostActions {
        let settings = settings
        return PostActions(settings: { settings }, secrets: secrets, clock: clock, command: runner)
    }

    func processor() -> PostProcessor {
        let settings = settings
        let environment = PostEnvironment(
            paths: temporary.paths, settings: { settings }, resumeStore: MemoryResumeStore(), secrets: secrets,
            allJobs: { [] }, system: system, prompt: FakePrompt(), tools: NoTools(), clock: clock)
        return PostProcessor(environment: environment, stages: [ActionsStage()], command: runner) { _ in }
    }

    func job(_ name: String = "a.zip", url: String = "http://127.0.0.1:1/dl/a.zip") throws -> Job {
        let file = folder.appending(path: name)
        try Data("payload".utf8).write(to: file)
        var job = Job(name: name, sources: [Source(url: URL(string: url)!)],
                      destinationDirectory: folder.path(percentEncoded: false), totalBytes: 7, status: .processing)
        job.finalPath = file.path(percentEncoded: false)
        return job
    }

    func run(_ job: Job) async -> Outcome { await Outcome(processor().run(job, partPath: "")) }

    func read(_ name: String) -> String? { try? String(contentsOf: folder.appending(path: name), encoding: .utf8) }
    var listing: Set<String> {
        Set((try? FileManager.default.contentsOfDirectory(atPath: folder.path(percentEncoded: false))) ?? [])
    }
}

private func isAlive(_ pid: pid_t) -> Bool { kill(pid, 0) == 0 }

/// Waits for another process or thread to get somewhere; generous, since the Mac may be busy.
private func eventually(_ condition: () -> Bool, sourceLocation: SourceLocation = #_sourceLocation) async {
    for _ in 0..<2_000 {
        if condition() { return }
        try? await Task.sleep(for: .milliseconds(10))
    }
    Issue.record("Condition never became true", sourceLocation: sourceLocation)
}

@Suite struct CommandTests {
    @Test(arguments: [
        "with space.bin", "q\"uote's.bin", "$(touch canary).bin", "`touch canary`.bin", "; touch canary;.bin",
        "a\ntouch canary\n.bin", "-rf.bin", "*.bin", "%n$HOME.bin",
    ])
    func P11_theNameArrivesExactlyAndNothingIsRun(_ name: String) async throws {
        let world = try ActionWorld(command: #"printf '%s' "$MACDM_FILE" > seen; printf '%s' $MACDM_NAME > name"#)
        let job = try world.job(name)
        let outcome = await world.run(job)
        #expect(outcome.warnings.isEmpty)
        #expect(world.read("seen") == job.finalPath)
        #expect(world.read("name") == name)
        #expect(world.listing == [name, "seen", "name"])
    }

    @Test func theValuesHoldNoSecretAndNoQuery() async throws {
        let world = try ActionWorld(command: "env | grep ^MACDM_ | sort > env; pwd > where")
        var job = try world.job(url: "https://user:pa55@example.com:8443/dl/a%20b.zip?token=s3cret#frag")
        job.request = RequestContext(hasCookie: true, hasAuthorization: true)
        try world.secrets.setJobSecrets(JobSecrets(cookie: "session=c00kie", authorization: "Bearer t0ken"), for: job.id)
        _ = await world.run(job)
        let environment = try #require(world.read("env"))
        let folder = world.folder.path(percentEncoded: false).trimmingSuffix("/")
        #expect(environment == """
        MACDM_CATEGORY=archives
        MACDM_DIR=\(folder)
        MACDM_FILE=\(folder)/a.zip
        MACDM_JOB_ID=\(job.id.uuidString)
        MACDM_NAME=a.zip
        MACDM_SIZE=7
        MACDM_STATUS=completed
        MACDM_URL=example.com/dl/a%20b.zip

        """)
        #expect(world.read("where") == ExtractedTree.realPath(folder).map { $0 + "\n" })
    }

    @Test func offByDefaultAndAJobCanOnlySwitchItOff() async throws {
        var world = try ActionWorld()
        world.settings.postCommand.text = "touch ran"
        #expect(!Settings().postCommand.enabled)
        var job = try world.job()
        job.postActions = PostActionOverride(runCommand: true)
        #expect(await world.run(job).stages.isEmpty)
        world.settings.postCommand.enabled = true
        job.postActions = PostActionOverride(runCommand: false)
        #expect(await world.run(job).stages.isEmpty)
        #expect(!world.listing.contains("ran"))
    }

    @Test func aFailingCommandIsReportedWithTheEndOfItsOutput() async throws {
        let world = try ActionWorld(command: "for i in {1..2000}; do echo line-$i; done; echo oops >&2; exit 3")
        let outcome = await world.run(try world.job())
        let warning = try #require(outcome.warnings.first)
        #expect(warning.hasPrefix("The command ended with status 3.\n"))
        #expect(warning.hasSuffix("line-2000\noops"))
        #expect(warning.utf8.count <= 4_200 && !warning.contains("line-1\n"))
        #expect(outcome.job?.warnings == [warning])
    }

    @Test func P12_aCommandThatTakesTooLongIsStopped() async throws {
        var world = try ActionWorld(command: "echo $$ > pid; /bin/sleep 600")
        let clock = ManualClock()
        world.clock = clock
        let job = try world.job()
        let processor = world.processor()
        let run = Task { await Outcome(processor.run(job, partPath: "")) }
        await eventually { clock.sleeperCount == 1 && world.read("pid")?.hasSuffix("\n") == true }
        await clock.advance(by: .seconds(600))
        let outcome = await run.value
        #expect(outcome.warnings.first?.hasPrefix("The command was stopped after 10 minutes.") == true)
        #expect(outcome.job != nil)
    }

    @Test func P12_onesThatIgnoreTerminationAreKilled() async throws {
        // The child writes its number only once it ignores the signal, so no start-up race.
        var world = try ActionWorld(
            command: #"trap '' TERM; /bin/sh -c 'trap "" TERM; echo $$ > pid; exec /bin/sleep 600' & wait"#)
        let clock = ManualClock()
        world.clock = clock
        let job = try world.job()
        let processor = world.processor()
        let run = Task { await Outcome(processor.run(job, partPath: "")) }
        await eventually { clock.sleeperCount == 1 && world.read("pid")?.hasSuffix("\n") == true }
        let child = try #require(world.read("pid").flatMap { pid_t($0.trimmingCharacters(in: .newlines)) })
        await clock.advance(by: .seconds(600))
        await eventually { clock.sleeperCount == 1 }
        #expect(isAlive(child))
        await clock.advance(by: .seconds(5))
        _ = await run.value
        await eventually { !isAlive(child) }
    }

    @Test func cancellingStopsTheCommandAndWhatItStarted() async throws {
        let world = try ActionWorld(command: "/bin/sleep 600 & echo $! > pid; wait")
        let job = try world.job()
        let processor = world.processor()
        let run = Task { await Outcome(processor.run(job, partPath: "")) }
        await eventually { world.read("pid")?.hasSuffix("\n") == true }
        let child = try #require(world.read("pid").flatMap { pid_t($0.trimmingCharacters(in: .newlines)) })
        await processor.cancel(job.id)
        _ = await run.value
        await eventually { !isAlive(child) }
    }

    @Test func oneCommandAtATime() async throws {
        let world = try ActionWorld(command: "echo start >> log; /bin/sleep 0.2; echo end >> log")
        let jobs = [try world.job("a.zip"), try world.job("b.zip"), try world.job("c.zip")]
        await withTaskGroup(of: Void.self) { group in
            for job in jobs { group.addTask { _ = await world.run(job) } }
        }
        #expect(world.read("log") == String(repeating: "start\nend\n", count: 3))
    }

    @Test func aFailedDownloadRunsItOnlyWhenAsked() async throws {
        var world = try ActionWorld(command: "echo $MACDM_STATUS >> status")
        var job = try world.job()
        job.status = .failed
        #expect(await world.actions.jobFailed(job).isEmpty)
        #expect(world.read("status") == nil)
        world.settings.postCommand.runOnFailure = true
        #expect(await world.actions.jobFailed(job).isEmpty)
        #expect(world.read("status") == "failed\n")
    }

    @Test func theTestButtonReturnsTheOutput() async throws {
        let world = try ActionWorld()
        let output = try await world.actions.testCommand(PostCommand(text: #"echo "$MACDM_NAME:$MACDM_STATUS:$MACDM_URL""#))
        #expect(output == "Sample file.zip:completed:example.com/Sample%20file.zip")
        #expect(try await world.actions.testCommand(PostCommand(text: "exit 2")) == "The command ended with status 2.")
    }
}

@Suite struct WebhookTests {
    @Test(arguments: [
        "https://example.com/h", "https://10.0.0.1/h", "http://127.0.0.1:8080/h", "http://localhost/h",
        "http://hook.localhost/h", "http://[::1]/h", "http://192.168.1.20/h", "http://10.1.2.3/h",
        "http://172.16.0.1/h", "http://172.31.255.255/h", "http://169.254.1.1/h", "http://[fd00::1]/h",
        "http://[fe80::1]/h", "http://[::ffff:192.168.0.1]/h",
    ])
    func allowedAddresses(_ address: String) {
        #expect(WebhookAddress.url(address) != nil)
    }

    @Test(arguments: [
        "", "example.com", "ftp://127.0.0.1/h", "file:///etc/passwd", "http://example.com/h", "http://8.8.8.8/h",
        "http://172.32.0.1/h", "http://192.169.0.1/h", "http://2130706433/h", "http://0x7f.1/h", "http://0.0.0.0/h",
        "http://127.0.0.1.example.com/h", "http://localhost.example.com/h", "http://printer.local/h",
        "http://[2001:db8::1]/h", "http://[::ffff:8.8.8.8]/h", "https://user:pw@example.com/h",
        "http://127.0.0.1@example.com/h", "https:///h",
    ])
    func refusedAddresses(_ address: String) {
        #expect(WebhookAddress.url(address) == nil)
    }

    @Test func P13_theMessageArrivesWithoutAnythingPrivate() async throws {
        var world = try ActionWorld()
        let hook = try LoopbackHook()
        defer { hook.stop() }
        world.settings.webhook = Webhook(enabled: true, hasURL: true)
        try world.secrets.set(hook.address, for: .webhookURL)
        var job = try world.job(url: "http://user:pa55@127.0.0.1:1/dl/private-path/a.zip?token=s3cret")
        job.startedAt = Date(timeIntervalSince1970: 1_000)
        job.completedAt = Date(timeIntervalSince1970: 1_007)
        job.verification = .passed
        try world.secrets.setJobSecrets(JobSecrets(cookie: "session=c00kie"), for: job.id)

        #expect(await world.run(job).warnings.isEmpty)

        let request = try #require(hook.requests.first)
        #expect(hook.requests.count == 1)
        #expect(request.head.hasPrefix("POST /hook?token=hook-s3cret "))
        #expect(request.head.lowercased().contains("content-type: application/json"))
        #expect(!request.head.lowercased().contains("cookie"))
        let text = String(decoding: request.body, as: UTF8.self)
        for secret in ["s3cret", "pa55", "c00kie", "private-path", "token"] { #expect(!text.contains(secret)) }
        #expect(request.json["event"] as? String == "download.completed")
        #expect(request.json["app"] as? String == "MacDM")
        let info = try #require(request.json["job"] as? [String: Any])
        #expect(Set(info.keys) == ["id", "name", "size", "category", "path", "host", "startedAt", "completedAt",
                                   "averageBytesPerSecond", "verification"])
        #expect(info["host"] as? String == "127.0.0.1")
        #expect(info["path"] as? String == job.finalPath)
        #expect(info["averageBytesPerSecond"] as? Int == 1)
        #expect(info["completedAt"] as? String == "1970-01-01T00:16:47Z")
        #expect(info["verification"] as? String == "passed")
    }

    @Test func P13_itTriesThreeTimesWithABackOff() async throws {
        var world = try ActionWorld()
        let clock = ManualClock()
        world.clock = clock
        let hook = try LoopbackHook([500, 503])
        defer { hook.stop() }
        world.settings.webhook = Webhook(enabled: true, hasURL: true)
        try world.secrets.set(hook.address, for: .webhookURL)
        let job = try world.job()
        let processor = world.processor()
        let run = Task { await Outcome(processor.run(job, partPath: "")) }
        await eventually { clock.sleeperCount == 1 }
        #expect(hook.requests.count == 1)
        await clock.advance(by: .seconds(2))
        await eventually { hook.requests.count == 2 && clock.sleeperCount == 1 }
        await clock.advance(by: .seconds(9))
        #expect(hook.requests.count == 2)
        await clock.advance(by: .seconds(1))
        #expect(await run.value.warnings.isEmpty)
        #expect(hook.requests.count == 3)
    }

    @Test func P13_redirectsAreNotFollowedAndTheWarningKeepsTheAddressOut() async throws {
        var world = try ActionWorld()
        let clock = ManualClock()
        world.clock = clock
        let hook = try LoopbackHook([302, 302, 307])
        defer { hook.stop() }
        world.settings.webhook = Webhook(enabled: true, hasURL: true)
        try world.secrets.set(hook.address, for: .webhookURL)
        let job = try world.job()
        let processor = world.processor()
        let run = Task { await Outcome(processor.run(job, partPath: "")) }
        for count in 1...2 {
            await eventually { hook.requests.count == count && clock.sleeperCount == 1 }
            await clock.advance(by: .seconds(10))
        }
        let outcome = await run.value
        #expect(outcome.warnings == ["The webhook did not accept the message. HTTP 307"])
        #expect(hook.requests.map(\.path) == Array(repeating: "/hook?token=hook-s3cret", count: 3))
    }

    @Test func failuresTheFinishedQueueAndTestsHaveTheirOwnMessages() async throws {
        var world = try ActionWorld()
        let hook = try LoopbackHook()
        defer { hook.stop() }
        try world.secrets.set(hook.address, for: .webhookURL)
        var job = try world.job()
        #expect(await world.actions.jobFailed(job).isEmpty)
        #expect(await world.actions.queueFinished() == nil)
        #expect(hook.requests.isEmpty)

        world.settings.webhook = Webhook(enabled: true, hasURL: true)
        job.status = .failed
        #expect(await world.actions.jobFailed(job).isEmpty)
        #expect(await world.actions.queueFinished() == nil)
        try await world.actions.testWebhook()
        #expect(hook.requests.map { $0.json["event"] as? String }
            == ["download.failed", "queue.finished", "download.completed"])
        #expect((hook.requests[0].json["job"] as? [String: Any])?["path"] == nil)
        #expect(Set(hook.requests[1].json.keys) == ["event", "app"])
    }

    @Test func anAddressThatIsNotAllowedIsNeverContacted() async throws {
        var world = try ActionWorld()
        world.settings.webhook = Webhook(enabled: true, hasURL: true)
        try world.secrets.set("http://example.com/hook?token=abc", for: .webhookURL)
        let outcome = await world.run(try world.job())
        #expect(outcome.warnings == [
            "The webhook address must use https, or http to this Mac or a private network address.",
        ])
        await #expect(throws: JobError.self) { try await world.actions.testWebhook() }
    }
}

@Suite struct OpenAfterDownloadTests {
    private func file(_ name: String, _ contents: String = "text", mode: mode_t = 0o644,
                      in temporary: TemporaryDirectory) throws -> URL {
        let url = temporary.url.appending(path: name)
        try Data(contents.utf8).write(to: url)
        chmod(url.path(percentEncoded: false), mode)
        return url
    }

    @Test(arguments: ["movie.mp4", "song.mp3", "photo.jpg", "paper.pdf", "notes.txt", "book.epub", "doc.docx", "a.zip"])
    func documentsAndMediaOpen(_ name: String) throws {
        let temporary = try TemporaryDirectory()
        #expect(OpenPolicy.mayOpen(try file(name, in: temporary)))
    }

    @Test(arguments: [
        "tool.command", "a.sh", "a.py", "a.rb", "a.pl", "a.app", "a.pkg", "a.dmg", "a.iso", "a.jar", "a.scpt",
        "a.terminal", "a.fileloc", "a.webloc", "a.inetloc", "a.html", "a.svg", "a.workflow", "a.mobileconfig",
        "a.exe", "a.unknownkind", "noextension", "a.docm", "a.xlsm", "a.js",
    ])
    func everythingElseIsOnlyShown(_ name: String) throws {
        let temporary = try TemporaryDirectory()
        #expect(!OpenPolicy.mayOpen(try file(name, in: temporary)))
    }

    @Test func theNameIsNotTrustedOnItsOwn() throws {
        let temporary = try TemporaryDirectory()
        #expect(!OpenPolicy.mayOpen(try file("run.txt", "#!/bin/sh\n", in: temporary)))
        #expect(!OpenPolicy.mayOpen(try file("run.pdf", mode: 0o755, in: temporary)))
        let link = temporary.url.appending(path: "link.pdf")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: try file("real.pdf", in: temporary))
        #expect(!OpenPolicy.mayOpen(link))
        for (name, opens) in [("folder", true), ("Fake.app", false)] {
            let folder = temporary.url.appending(path: name)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            #expect(OpenPolicy.mayOpen(folder) == opens, "\(name)")
        }
    }

    @Test func openRevealsWhatItMayNotOpen() async throws {
        var world = try ActionWorld()
        world.settings.afterEachDownload = .open
        _ = await world.run(try world.job("a.pdf"))
        _ = await world.run(try world.job("a.command"))
        var job = try world.job("b.pdf")
        job.postActions = PostActionOverride(afterEach: .reveal)
        _ = await world.run(job)
        #expect(world.system.calls == ["open a.pdf", "reveal a.command", "reveal b.pdf"])
    }
}
