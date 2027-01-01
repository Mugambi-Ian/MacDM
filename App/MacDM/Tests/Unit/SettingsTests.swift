import Foundation
import MacDMImport
import MacDMModels
import Synchronization
import Testing
@testable import MacDM

final class FakeSecrets: SecretStoring {
    private let values = Mutex<[String: String]>([:])
    private let failing = Mutex(false)

    var fails: Bool {
        get { failing.withLock { $0 } }
        set { failing.withLock { $0 = newValue } }
    }

    func get(_ key: SecretKey) throws -> String? { values.withLock { $0[key.account] } }

    func set(_ value: String?, for key: SecretKey) throws {
        if fails { throw CocoaError(.fileWriteNoPermission) }
        values.withLock { $0[key.account] = value }
    }

    func removeAll(forJob id: Job.ID) throws {
        for key in SecretKey.all(forJob: id) { try set(nil, for: key) }
    }
}

actor FakeHostProfiles: HostProfileStoring {
    private(set) var resets = 0
    func profile(forHost host: String) async -> HostProfile? { nil }
    func save(_ profile: HostProfile) async {}
    func reset() async { resets += 1 }
}

extension Fixture {
    /// Replaces everything outside the model, so a test touches neither disk nor keychain.
    @discardableResult
    func useSupport(importer: FakeImporter = FakeImporter(), secrets: FakeSecrets = FakeSecrets(),
                    browsers: FakeBrowserImporter = FakeBrowserImporter(), otherApps: FakeOtherApps = FakeOtherApps(), extensions: FakeExtensions = FakeExtensions(),
                    installed: [ChromiumBrowser] = [], firstLaunch: Bool = true, offers: Bool = true) -> SupportServices {
        let directory = URL(filePath: "/nonexistent/macdm-tests", directoryHint: .isDirectory)
        let support = SupportServices(
            paths: AppPaths(dataDirectory: directory, hyperDMDirectory: directory, defaultDownloadDirectory: directory),
            secrets: secrets, hostProfiles: FakeHostProfiles(), importer: importer,
            browserImporter: browsers, otherApps: otherApps, extensions: extensions, installedBrowsers: { installed },
            prepareExtension: { directory.appending(path: "WebExtension", directoryHint: .isDirectory) },
            isFirstLaunch: firstLaunch, offersWelcome: offers)
        model.support = support
        return support
    }

    func stored() async -> Settings { (try? await model.services.settings.load()) ?? Settings() }

    func eventuallyStored(_ condition: (Settings) -> Bool, sourceLocation: SourceLocation = #_sourceLocation) async {
        for _ in 0..<500 {
            if condition(await stored()) { return }
            try? await Task.sleep(for: .milliseconds(10))
        }
        Issue.record("Settings were not saved", sourceLocation: sourceLocation)
    }
}

@MainActor
struct SettingsTests {
    @Test func aBindingAppliesAtOnceAndIsSaved() async {
        let fixture = Fixture()
        let model = fixture.model
        model.setting(\.compactRows).wrappedValue = true
        model.setting(\.duplicatePolicy).wrappedValue = .skip
        #expect(model.settings.compactRows)
        await fixture.eventuallyStored { $0.compactRows && $0.duplicatePolicy == .skip }
    }

    @Test func numbersAreKeptInRange() {
        let fixture = Fixture()
        let model = fixture.model
        model.setting(\.maxRunningJobs, in: SettingsRange.runningJobs).wrappedValue = -4
        model.setting(\.connectTimeout, in: SettingsRange.connectTimeout).wrappedValue = 1
        model.adaptiveStartSlider.wrappedValue = 99
        #expect(model.settings.maxRunningJobs == 0)
        #expect(model.settings.connectTimeout == 5)
        #expect(model.settings.adaptiveStart == 32)
        model.adaptiveStartSlider.wrappedValue = .nan
        #expect(model.settings.adaptiveStart == 32)
    }

    @Test func connectionsSwitchBetweenAdaptiveAndFixed() {
        let fixture = Fixture()
        let model = fixture.model
        #expect(model.usesAdaptiveConnections.wrappedValue)
        model.fixedConnections.wrappedValue = 4
        #expect(model.settings.defaultConnectionPolicy == .default, "ignored while adaptive")
        model.usesAdaptiveConnections.wrappedValue = false
        #expect(model.settings.defaultConnectionPolicy == .fixed(8))
        model.fixedConnections.wrappedValue = 64
        #expect(model.settings.defaultConnectionPolicy == .fixed(64))
        model.fixedConnections.wrappedValue = 1_000
        #expect(model.settings.defaultConnectionPolicy == .fixed(256))
        model.usesAdaptiveConnections.wrappedValue = true
        #expect(model.settings.defaultConnectionPolicy == .default)
    }

    /// The owner may let adaptive downloads go beyond the usual 32, up to 256.
    @Test func theAdaptiveCeilingIsTheOwnersToSet() {
        let fixture = Fixture()
        let model = fixture.model
        #expect(model.settings.adaptiveMaximum == 32)
        let ceiling = model.setting(\.adaptiveMaximum, in: SettingsRange.connections)
        ceiling.wrappedValue = 128
        #expect(model.settings.adaptiveMaximum == 128)
        ceiling.wrappedValue = 5_000
        #expect(model.settings.adaptiveMaximum == 256)
        ceiling.wrappedValue = 0
        #expect(model.settings.adaptiveMaximum == 1)
        #expect(ConnectionChoice.all.map(\.count) == [0, 1, 4, 8, 16, 32, 64, 128, 256])
    }

    @Test func textSettingsAreCleaned() {
        let fixture = Fixture()
        let model = fixture.model
        model.setUserAgent("  ")
        #expect(model.settings.userAgent == Settings().userAgent)
        model.setProxyBypass("a.example.com, b.example.com;c.example.com  d.example.com")
        #expect(model.settings.proxyBypass == ["a.example.com", "b.example.com", "c.example.com", "d.example.com"])
        model.setDownloadDirectory("/nonexistent/folder/")
        #expect(model.settings.downloadDirectory == "/nonexistent/folder")
    }

    @Test func aProxyPasswordGoesToTheSecretStoreOnly() async throws {
        let fixture = Fixture()
        let secrets = FakeSecrets()
        fixture.useSupport(secrets: secrets)
        let model = fixture.model
        #expect(model.setProxy("http://me:hunter2@proxy.example.com:8080") == nil)
        #expect(model.settings.proxy == "http://me@proxy.example.com:8080")
        #expect(try secrets.get(.proxyPassword) == "hunter2")
        await fixture.eventuallyStored { $0.proxy == "http://me@proxy.example.com:8080" }
        let encoded = String(decoding: try MacDMJSON.encoder().encode(await fixture.stored()), as: UTF8.self)
        #expect(!encoded.contains("hunter2"))

        #expect(model.setProxyPassword("other") == nil)
        #expect(try secrets.get(.proxyPassword) == "other")
        #expect(model.setProxy("") == nil)
        #expect(try secrets.get(.proxyPassword) == nil)
    }

    @Test(arguments: ["proxy.example.com:8080", "ftp://proxy.example.com", "http://", "http://me:12/34@proxy.example.com",
                      "http://me:12#34@proxy.example.com", "http://me:12?34@proxy.example.com", "not a proxy"])
    func anAddressThatCouldHoldAPasswordInTheOpenIsRefused(_ text: String) {
        let fixture = Fixture()
        fixture.useSupport()
        #expect(fixture.model.setProxy(text) != nil)
        #expect(fixture.model.settings.proxy.isEmpty)
    }

    @Test func nothingIsSavedWhenThePasswordCannotBeStored() {
        let fixture = Fixture()
        let secrets = FakeSecrets()
        secrets.fails = true
        fixture.useSupport(secrets: secrets)
        #expect(fixture.model.setProxy("socks5://me:hunter2@127.0.0.1:1080") != nil)
        #expect(fixture.model.settings.proxy.isEmpty)
    }

    @Test func diagnosticsHoldNoAddressesPathsOrCommands() throws {
        var settings = Settings()
        settings.downloadDirectory = "/Users/someone/Secret Folder"
        settings.proxy = "http://me@proxy.example.com:8080"
        settings.proxyBypass = ["internal.example.com"]
        settings.userAgent = "Agent token=abc123"
        settings.postCommand = PostCommand(text: "curl https://hook.example.com/abc123", enabled: true)
        settings.captureBlockedSites = ["blocked.example.com"]
        let fixture = Fixture()
        let jobs = [fixture.job("private-name.zip"), fixture.job("another.zip", .paused)]
        let diagnostics = Diagnostics(settings: settings, jobs: jobs, appVersion: "1.0", systemVersion: "26")
        #expect(diagnostics.jobCount == 2)
        #expect(diagnostics.jobsByStatus == ["completed": 1, "paused": 1])
        #expect(diagnostics.settings.proxyConfigured && !diagnostics.settings.usesDefaultUserAgent)
        let text = String(decoding: try diagnostics.json(), as: UTF8.self)
        for secret in ["example.com", "abc123", "Secret Folder", "private-name", "curl", "://"] {
            #expect(!text.contains(secret), "\(secret)")
        }
    }

    @Test func aDevelopmentRunNeverLooksAtTheRealHyperDMFolder() {
        let real = AppPaths.current(environment: [:]).hyperDMDirectory
        for environment in [["MACDM_DATA_DIR": "/nonexistent/data"], ["XCTestConfigurationFilePath": "x"]] {
            #expect(SupportServices.paths(environment: environment).hyperDMDirectory != real)
        }
        let explicit = SupportServices.paths(environment: ["MACDM_DATA_DIR": "/nonexistent/data",
                                                           "MACDM_HYPERDM_DIR": "/nonexistent/hyperdm"])
        #expect(explicit.hyperDMDirectory.path(percentEncoded: false) == "/nonexistent/hyperdm/")
        #expect(SupportServices.paths(environment: [:]).hyperDMDirectory == real)
    }
}
