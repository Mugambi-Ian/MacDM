import Foundation
import MacDMImport
import MacDMModels
import Testing
@testable import MacDM

@MainActor
struct WelcomeTests {
    private let fixture = Fixture()
    private let hyperDM = FakeImporter()
    private let browsers = FakeBrowserImporter()
    private let otherApps = FakeOtherApps()
    private let control = FakeCapture()

    init() {
        hyperDM[\.available] = false
        browsers[\.scan] = BrowserSamples.scan
        browsers[\.summary] = BrowserSamples.summary
    }

    private func open(extensions: FakeExtensions = FakeExtensions(), installed: [ChromiumBrowser] = []) throws -> WelcomeModel {
        fixture.useSupport(importer: hyperDM, browsers: browsers, otherApps: otherApps, extensions: extensions, installed: installed)
        return try #require(fixture.model.openWelcome(control: control))
    }

    private func offerHyperDM() {
        hyperDM[\.available] = true
        let job = fixture.job("one.zip", .paused)
        hyperDM[\.plan] = ImportPlan(hyperDMWasRunning: false, jobs: [PlannedJob(job: job, action: .importFresh(reason: "No partial file"))],
                                     settings: Settings(), settingsImported: ["maxRunningJobs"])
        hyperDM[\.events] = [.finished(ImportReport(
            date: .now, hyperdmVersion: nil, hyperdmWasRunning: false, settingsImported: 1, settingsSkipped: [],
            jobs: [.init(id: job.id, name: job.name, result: .imported)], unmappedKeys: []))]
    }

    // MARK: When it comes

    @Test func itIsOfferedOnce() async {
        fixture.useSupport()
        #expect(await fixture.model.shouldOfferWelcome())
        #expect(await !fixture.model.shouldOfferWelcome(), "once for each launch")
        fixture.model.didOfferWelcome = false
        #expect(await fixture.model.shouldOfferWelcome(), "it has not been on screen yet")
        fixture.model.welcomeDidAppear()
        await fixture.eventuallyStored { $0.welcomeShown }
        fixture.model.didOfferWelcome = false
        #expect(await !fixture.model.shouldOfferWelcome())
    }

    @Test func itStaysAwayFromTestsAndSampleData() async {
        fixture.useSupport(offers: false)
        #expect(await !fixture.model.shouldOfferWelcome())
        #expect(!SupportServices.make(for: fixture.model.services, environment: [AppPaths.dataDirectoryVariable: "/nonexistent/macdm-tests"]).offersWelcome, "sample data")
    }

    @Test func aDevelopmentRunLooksInItsOwnFolder() {
        let paths = AppPaths.current(environment: [AppPaths.dataDirectoryVariable: "/nonexistent/data"])
        func folder(_ environment: [String: String], _ isDevelopment: Bool) -> String {
            SupportServices.browserDirectory(paths: paths, isDevelopment: isDevelopment, environment: environment).path(percentEncoded: false)
        }
        #expect(folder([:], true) == "/nonexistent/data/browsers/")
        #expect(folder([AppPaths.browserDirectoryVariable: ""], true) == "/nonexistent/data/browsers/")
        #expect(folder([AppPaths.browserDirectoryVariable: "/nonexistent/b"], true) == "/nonexistent/b/")
        #expect(folder([:], false) == URL.applicationSupportDirectory.path(percentEncoded: false))
        func home(_ environment: [String: String], _ isDevelopment: Bool) -> String {
            SupportServices.importHome(paths: paths, isDevelopment: isDevelopment, environment: environment).path(percentEncoded: false)
        }
        #expect(home([:], true) == "/nonexistent/data/import-home/")
        #expect(home([AppPaths.importHomeVariable: ""], true) == "/nonexistent/data/import-home/")
        #expect(home([AppPaths.importHomeVariable: "/nonexistent/h"], true) == "/nonexistent/h/")
        #expect(home([:], false) == URL.homeDirectory.path(percentEncoded: false))
    }

    @Test func oneImportAtATime() throws {
        let welcome = try open()
        #expect(fixture.model.openWelcome(control: control) === welcome)
        fixture.model.closeWelcome()
        #expect(fixture.model.welcome == nil)
        fixture.model.showBrowserImport()
        #expect(fixture.model.browserImport != nil)
        fixture.model.showImportSheet()
        #expect(fixture.model.importSession == nil)
        #expect(fixture.model.openWelcome(control: control) == nil)
    }

    @Test func theWelcomeWindowWaitsForAnOpenSheet() async throws {
        offerHyperDM()
        let welcome = try open()
        await goToImport(welcome)
        // From the menu, while the welcome window is open.
        fixture.model.showBrowserImport()
        #expect(fixture.model.browserImport != nil)
        await welcome.startImport()
        #expect(hyperDM[\.committed].isEmpty && browsers[\.imported].isEmpty && !welcome.didImport)
        fixture.model.browserImport = nil
        await welcome.startImport()
        #expect(hyperDM[\.committed].count == 1 && browsers[\.imported].count == 1)
    }

    // MARK: Steps

    @Test func passingOverEverythingChangesNothing() async throws {
        offerHyperDM()
        let before = fixture.model.settings
        let welcome = try open()
        #expect(welcome.step == .welcome && welcome.action == .next && welcome.canPassOver && !welcome.canGoBack)
        #expect(browsers[\.scans] == 0 && hyperDM[\.plans] == 0, "nothing is read before that step")
        welcome.next()
        await welcome.prepareImport()
        #expect(welcome.step == .importing && welcome.action == .startImport && welcome.canPassOver && welcome.canGoBack)
        welcome.next()
        #expect(welcome.step == .browserExtension && welcome.action == .next && !welcome.canPassOver)
        welcome.next()
        #expect(welcome.step == .done && welcome.action == .finish)
        welcome.next()
        #expect(welcome.step == .done)
        #expect(welcome.outcomes.map(\.isDone) == [true, false, false, false])
        #expect(browsers[\.imported].isEmpty && hyperDM[\.committed].isEmpty && fixture.model.settings == before)
        #expect(fixture.system.copied == nil && fixture.system.launched.isEmpty && fixture.system.revealed.isEmpty)
        for step in [WelcomeModel.Step.browserExtension, .importing, .welcome, .welcome] {
            welcome.back()
            #expect(welcome.step == step)
        }
    }

    @Test func bothAreImportedAndTheResultsStay() async throws {
        offerHyperDM()
        let welcome = try open()
        welcome.next()
        await welcome.prepareImport()
        #expect(welcome.hyperDM?.phase == .preview && welcome.browsers.phase == .ready)
        await welcome.startImport()
        #expect(hyperDM[\.committed].count == 1 && browsers[\.imported].count == 1)
        #expect(welcome.browsers.phase == .finished(BrowserSamples.summary))
        #expect(welcome.action == .next && !welcome.canPassOver)
        // Coming back does not start again.
        welcome.next()
        welcome.back()
        await welcome.prepareImport()
        #expect(browsers[\.scans] == 1 && welcome.action == .next)
        #expect(welcome.outcomes.map(\.isDone) == [true, true, true, false])
        #expect(welcome.outcomes[1].title.hasSuffix(": 1") && welcome.outcomes[2].title.contains("1,258"))
    }

    @Test func otherAppsAreImportedBetweenHyperDMAndTheBrowsers() async throws {
        offerHyperDM()
        otherApps[\.scan] = OtherAppSamples.scan
        otherApps[\.summary] = OtherAppSamples.summary
        let welcome = try open()
        await goToImport(welcome)
        #expect(welcome.outcomes.map(\.isDone) == [true, false, false, false, false])
        await welcome.startImport()
        #expect(otherApps[\.imported] == [[.transmission, .qBittorrent, .motrix]] && browsers[\.imported].count == 1)
        #expect(welcome.outcomes.map(\.id) == [.folder, .hyperDM, .apps, .browsers, .browserExtension])
        #expect(welcome.outcomes[2].isDone)
    }

    @Test func stoppingOtherAppsStopsTheRest() async throws {
        otherApps[\.scan] = OtherAppSamples.scan
        let welcome = try open()
        await goToImport(welcome)
        otherApps[\.hangs] = true
        let work = Task { await welcome.startImport() }
        await fixture.eventually { welcome.managers.apps.phase == .importing }
        #expect(welcome.action == .stop && !welcome.canGoBack)
        welcome.stopImport()
        await work.value
        #expect(otherApps[\.stopped] == 1 && browsers[\.imported].isEmpty && welcome.action == .startImport)
    }

    @Test func stoppingTooLateStillStopsTheRest() async throws {
        otherApps[\.scan] = OtherAppSamples.scan
        otherApps[\.summary] = OtherAppSamples.summary
        otherApps[\.isLate] = true
        let welcome = try open()
        await goToImport(welcome)
        let work = Task { await welcome.startImport() }
        await fixture.eventually { welcome.managers.apps.phase == .importing && !otherApps[\.imported].isEmpty }
        welcome.stopImport()
        await work.value
        #expect(welcome.managers.apps.phase == .finished(OtherAppSamples.summary) && browsers[\.imported].isEmpty)
    }

    @Test func quittingDuringHyperDMsImportStartsNoOther() async throws {
        offerHyperDM()
        otherApps[\.scan] = OtherAppSamples.scan
        fixture.useSupport(importer: hyperDM, otherApps: otherApps)
        fixture.model.showImportSheet()
        let sheet = try #require(fixture.model.importSession)
        await sheet.load()
        let gate = AsyncStream<Void>.makeStream()
        hyperDM[\.gate] = gate.stream
        let work = Task { await sheet.startImport() }
        await fixture.eventually { hyperDM[\.committed].count == 1 }
        await fixture.model.shutDown()
        gate.continuation.finish()
        _ = await work.value
        #expect(otherApps[\.imported].isEmpty)
    }

    @Test func quittingWaitsForAnImportFromOtherApps() async throws {
        otherApps[\.scan] = OtherAppSamples.scan
        fixture.useSupport(importer: hyperDM, otherApps: otherApps)
        fixture.model.showImportSheet()
        let sheet = try #require(fixture.model.importSession)
        await sheet.load()
        otherApps[\.hangs] = true
        let work = Task { await sheet.startImport() }
        await fixture.eventually { sheet.apps.phase == .importing }
        await fixture.model.shutDown()
        #expect(otherApps[\.stopped] == 1 && sheet.apps.phase == .ready)
        _ = await work.value
    }

    @Test func hyperDMCanBeLeftOut() async throws {
        offerHyperDM()
        let welcome = try open()
        await goToImport(welcome)
        welcome.managers.importsHyperDM = false
        await welcome.startImport()
        #expect(hyperDM[\.committed].isEmpty && browsers[\.imported].count == 1)
        #expect(welcome.outcomes.map(\.isDone) == [true, false, true, false])
    }

    @Test func withNothingToImportItGoesOn() async throws {
        browsers[\.scan] = BrowserScan(profiles: [])
        let welcome = try open()
        await goToImport(welcome)
        #expect(welcome.hyperDM == nil && welcome.action == .next && !welcome.canPassOver)
        #expect(!welcome.outcomes.contains { $0.id == .hyperDM })
        await welcome.startImport()
        #expect(browsers[\.imported].isEmpty)
    }

    @Test func theChosenFolderOutlivesImportedSettings() async throws {
        offerHyperDM()
        let welcome = try open()
        welcome.chooseFolder("/nonexistent/mine/")
        #expect(fixture.model.settings.downloadDirectory == "/nonexistent/mine")
        await goToImport(welcome)
        await fixture.eventuallyStored { $0.downloadDirectory == "/nonexistent/mine" }
        _ = try await fixture.model.services.settings.update { $0.downloadDirectory = "/nonexistent/theirs" }
        await welcome.startImport()
        #expect(fixture.model.settings.downloadDirectory == "/nonexistent/mine")
        await fixture.eventuallyStored { $0.downloadDirectory == "/nonexistent/mine" && $0.welcomeShown }
    }

    @Test func closingStopsAnImport() async throws {
        let welcome = try open()
        await goToImport(welcome)
        browsers[\.hangs] = true
        let work = Task { await welcome.startImport() }
        await fixture.eventually { welcome.browsers.phase == .importing }
        #expect(welcome.action == .stop && !welcome.canGoBack)
        welcome.next()
        #expect(welcome.step == .importing)
        fixture.model.closeWelcome()
        await work.value
        #expect(welcome.browsers.phase == .ready && fixture.model.welcome == nil)
        #expect(fixture.model.openWelcome(control: control)?.step == .welcome)
    }

    /// Its copies of the history and of partial files would stay behind.
    @Test func quittingStopsAnImportAndWaitsForIt() async throws {
        let welcome = try open()
        await goToImport(welcome)
        browsers[\.hangs] = true
        let work = Task { await welcome.startImport() }
        await fixture.eventually { welcome.browsers.phase == .importing }
        await fixture.model.shutDown()
        #expect(welcome.browsers.phase == .ready && browsers[\.stopped] == 1)
        welcome.browsers.cancel()
        await work.value
    }

    private func goToImport(_ welcome: WelcomeModel) async {
        welcome.next()
        await welcome.prepareImport()
    }
}

@MainActor
struct BrowserImportSessionTests {
    private let importer = FakeBrowserImporter()
    init() { importer[\.scan] = BrowserSamples.scan }

    @Test func everythingIsCountedBeforeAnyImport() async {
        let session = BrowserImportSession(importer: importer)
        #expect(session.phase == .idle && !session.canImport)
        await session.load()
        #expect(session.phase == .ready && session.canImport)
        #expect(session.selected == [BrowserSamples.personal.id, BrowserSamples.work.id])
        #expect(session.rows.map(\.title) == ["Google Chrome – Personal", "Google Chrome – Work", "Arc – Default", "Microsoft Edge – Profile 1", "Vivaldi"])
        #expect(session.rows[0].detail == "Finished: 1,204, Unfinished: 6, Canceled: 11, File gone: 312")
        #expect(session.rows[2].detail == "Nothing new to import" && !session.rows[2].canImport)
        #expect(session.rows[3].isProblem && session.rows[3].detail == HistoryProblem.busy.message)
        #expect(session.count(.finished) == 1_241 && session.continuable == 2)
        #expect(session.leftOut == [.dangerous: 3, .unsupportedLink: 48, .alreadyInMacDM: 9, .repeated: 2])
        #expect(!session.kinds.contains(.missingFile), "history without a file is off")
        #expect(!session.kinds.contains(.cancelled), "what the owner cancelled is off")
        #expect(importer[\.imported].isEmpty)
    }

    @Test func onlyWhatWasChosenIsAskedFor() async {
        let session = BrowserImportSession(importer: importer)
        await session.load()
        session.selected = [BrowserSamples.work.id, "chrome/Gone"]
        session.continuesPartialFiles = false
        await session.startImport()
        #expect(importer[\.imported] == [BrowserImportSelection(profiles: [BrowserSamples.work.id], kinds: [.finished, .unfinished], continuesPartialFiles: false)])
        guard case .finished = session.phase else { Issue.record("not finished"); return }
        await session.startImport()
        #expect(importer[\.imported].count == 1)
    }

    @Test func withoutAProfileOrAKindThereIsNothingToImport() async {
        let session = BrowserImportSession(importer: importer)
        await session.load()
        session.kinds = [.unfinished]
        #expect(session.canImport && session.continuable == 2)
        session.selected = [BrowserSamples.work.id]
        #expect(!session.canImport && session.continuable == 0)
        session.kinds = []
        session.selected = [BrowserSamples.personal.id]
        #expect(!session.canImport)
        // A second look keeps the choice.
        await session.load()
        #expect(session.selected == [BrowserSamples.personal.id] && session.kinds.isEmpty)
    }

    @Test func aFailureCanBeTriedAgain() async {
        importer[\.fails] = true
        let session = BrowserImportSession(importer: importer)
        await session.load()
        guard case .failed = session.phase else { Issue.record("expected a failure"); return }
        importer[\.fails] = false
        await session.load()
        #expect(session.phase == .ready)
    }

    @Test func progressIsShownAndStops() async {
        importer[\.hangs] = true
        importer[\.progress] = [.reading(BrowserSamples.work, number: 2, of: 4)]
        let session = BrowserImportSession(importer: importer)
        let work = Task { await session.load() }
        for _ in 0..<500 where session.progressFraction == nil { try? await Task.sleep(for: .milliseconds(10)) }
        #expect(session.progressText == "Reading Google Chrome – Work…" && session.progressFraction == 0.25)
        session.cancel()
        await work.value
        #expect(session.phase == .idle)
        importer[\.hangs] = false
        await session.load()
        #expect(session.phase == .ready)
    }

    @Test func theWordsFitTheNumbers() {
        #expect(BrowserImportWording.total(BrowserImportSummary()) == "Nothing new was imported")
        #expect(BrowserImportWording.total(BrowserImportSummary(imported: [.finished: 1])) == "1 download was imported")
        #expect(BrowserImportWording.total(BrowserSamples.summary) == "1,258 downloads were imported")
        #expect(Set(BrowserLeftOutReason.allCases.map(BrowserImportWording.reason)).count == BrowserLeftOutReason.allCases.count)
    }
}

@MainActor
struct ExtensionSetupTests {
    private let fixture = Fixture()
    private let control = FakeCapture()
    private let extensions = FakeExtensions([BrowserSamples.personal, BrowserSamples.work, BrowserSamples.edge])

    @MainActor private final class Heard { var texts: [String] = [] }

    private func make(installed: [ChromiumBrowser] = [.chrome, .arc], heard: Heard = Heard()) -> ExtensionSetupModel {
        fixture.useSupport(extensions: extensions, installed: installed)
        return ExtensionSetupModel(app: fixture.model, control: control) { heard.texts.append($0) }
    }

    @Test func eachProfileOfAnInstalledBrowserIsListed() async {
        let setup = make()
        await setup.refresh()
        // Edge has data here, but is not installed; Arc has not been opened yet.
        #expect(setup.targets.map(\.title) == ["Google Chrome – Personal", "Google Chrome – Work", "Arc", "Safari"])
        #expect(setup.selectedID == BrowserSamples.personal.id)
        #expect(setup.extensionText == "Not detected" && setup.connectionText == "Not connected yet" && setup.captureProblem == nil)
        setup.selectedID = BrowserSamples.work.id
        extensions.set(BrowserSamples.work, .loaded)
        await setup.refresh()
        #expect(setup.selectedID == BrowserSamples.work.id && setup.extensionText == "Loaded in this profile")
        extensions.set(BrowserSamples.work, .turnedOff)
        await setup.refresh()
        #expect(setup.extensionText.hasSuffix("turned off"))
    }

    @Test func withoutABrowserThereIsSafari() async {
        let setup = make(installed: [])
        await setup.refresh()
        #expect(setup.selected == .safari)
        await setup.openExtensionsPage()
        #expect(fixture.system.launched.isEmpty)
        await setup.openSafariSettings()
        #expect(fixture.system.safariSettingsShown == 1 && setup.notes[.safari] == nil)
        fixture.system.opensApplications = false
        await setup.openSafariSettings()
        #expect(setup.notes[.safari] != nil)
    }

    @Test func aNewConnectionIsNoticedAndSaidOnce() async {
        let heard = Heard()
        await control.see("Edge", at: .now)
        let setup = make(heard: heard)
        await setup.refresh()
        #expect(heard.texts.isEmpty && setup.connectedNames == ["Edge"], "it was connected before")
        await control.see("Chrome", at: .now)
        await setup.refresh()
        await control.see("Chrome", at: .now)
        await setup.refresh()
        #expect(heard.texts == ["Chrome is connected to MacDM."] && setup.newlyConnected == ["Chrome"])
        #expect(setup.connectionText == "Connected")
        setup.selectedID = ChromiumBrowser.arc.id
        #expect(setup.connectionText == "Connected, shown as Chrome")
    }

    @Test func theStepsActOnTheChosenProfile() async {
        let setup = make()
        await setup.refresh()
        setup.selectedID = BrowserSamples.work.id
        await setup.openExtensionsPage()
        #expect(fixture.system.launched == ["com.google.Chrome --profile-directory=Profile 1 chrome://extensions"])
        #expect(fixture.system.copied == "chrome://extensions" && setup.notes[.page] != nil)
        fixture.system.opensApplications = false
        await setup.openExtensionsPage()
        #expect(setup.notes[.page]?.contains("could not be opened") == true)
        setup.showFolder()
        #expect(fixture.system.revealed.map(\.lastPathComponent) == ["WebExtension"])
        #expect(fixture.system.copied?.hasSuffix("/macdm-tests/WebExtension") == true)
        #expect(setup.notes[.folder] != nil && setup.notes[.page] == nil, "the address is no longer on the pasteboard")
        await setup.copyToken()
        #expect(await fixture.system.concealed == control.secret)
        #expect(setup.notes[.token] != nil)
        setup.selectedID = ChromiumBrowser.arc.id
        #expect(setup.notes.isEmpty, "notes belong to the browser they were made for")
    }

    @Test func aMissingExtensionIsSaid() {
        let setup = make()
        fixture.model.support.prepareExtension = { throw ExtensionInstaller.Failure.noBundledExtension }
        setup.showFolder()
        #expect(fixture.system.revealed.isEmpty && fixture.system.copied == nil && setup.notes[.folder]?.contains("Reinstall") == true)
    }

    @Test func captureCanBeTurnedOnHere() async {
        let setup = make()
        await setup.capture.setEnabled(false)
        await setup.refresh()
        #expect(setup.captureProblem == "Off" && setup.canTurnOnCapture)
        await setup.turnOnCapture()
        #expect(setup.captureProblem == nil && fixture.model.settings.captureAPIEnabled)

        let unavailable = ExtensionSetupModel(app: fixture.model, control: UnavailableCapture())
        await unavailable.refresh()
        #expect(unavailable.captureProblem != nil && !unavailable.canTurnOnCapture && unavailable.capture.token == nil)
    }

    @Test func withTheSystemHooksOffNothingIsTouched() async {
        let actions = WorkspaceActions()
        #expect(actions.hooksDisabled, "tests never reach the pasteboard, the Finder or a browser")
        #expect(await !actions.openApplication("com.google.Chrome", arguments: ["chrome://extensions"]))
        #expect(await !actions.openSafariExtensionSettings())
        #expect(actions.pasteboardText() == nil)
    }
}
