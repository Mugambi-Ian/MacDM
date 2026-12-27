import AppKit
import Foundation
import MacDMModels
import Testing
@testable import MacDM

@MainActor
struct MenuBarDockTests {
    private func state(_ summary: QueueSummary, speed: Bool = false, failed: Bool = false) -> MenuBarState {
        .make(summary: summary, showSpeed: speed, failed: failed)
    }

    @Test func N1_labelFollowsTheQueue() {
        #expect(state(QueueSummary()).kind == .idle)
        #expect(state(QueueSummary(running: 1)).kind == .downloading)
        #expect(state(QueueSummary(waiting: 2)).kind == .waiting)
        #expect(state(QueueSummary(running: 1, waiting: 2)).kind == .downloading)
        #expect(state(QueueSummary(running: 1), failed: true).kind == .failed)
        #expect(state(QueueSummary(running: 1, totalBytesPerSecond: 7_900_000)).speed == nil)
        #expect(state(QueueSummary(running: 1, totalBytesPerSecond: 7_900_000), speed: true).speed
            == Format.speed(7_900_000))
        #expect(state(QueueSummary(), speed: true).speed == nil)
        #expect(MenuBarState.Kind.idle.symbol == "arrow.down.circle")
        #expect(MenuBarState.Kind.downloading.symbol == "arrow.down.circle.fill")
        #expect(MenuBarState.Kind.waiting.symbol == "clock.arrow.circlepath")
        #expect(MenuBarState.Kind.failed.symbol == "exclamationmark.circle")
    }

    @Test func N1_widthDoesNotChangeWithTheNumber() {
        let speeds: [Double] = [0, 1, 999, 1_000, 52_300, 999_000, 1_000_000, 7_900_000, 111_111_111,
                                999_900_000, 2_340_000_000]
        let widths = Set(speeds.map { speed in
            MenuBarImage.make(state(QueueSummary(running: 1, totalBytesPerSecond: speed), speed: true)).size.width
        })
        #expect(widths.count == 1)
        let image = MenuBarImage.make(MenuBarState(kind: .idle))
        #expect(image.isTemplate)
        #expect(image.size.width == MenuBarImage.make(MenuBarState(kind: .waiting)).size.width)
    }

    @Test func labelChangesAtMostOncePerSecond() async {
        let fixture = DesktopFixture { $0.showSpeedInMenuBar = true }
        fixture.model.handle(.summary(QueueSummary(running: 1, totalBytesPerSecond: 1_000)))
        #expect(fixture.desktop.menuBar.speed == Format.speed(1_000))
        fixture.model.handle(.summary(QueueSummary(running: 1, totalBytesPerSecond: 2_000)))
        fixture.model.handle(.summary(QueueSummary(running: 1, totalBytesPerSecond: 3_000)))
        #expect(fixture.desktop.menuBar.speed == Format.speed(1_000))
        await fixture.time.advance(.seconds(1))
        #expect(fixture.desktop.menuBar.speed == Format.speed(3_000))
    }

    @Test func aFailureShowsUntilTheWindowComesForward() async {
        let fixture = DesktopFixture()
        let job = fixture.job("a.zip", .running)
        fixture.model.handle(.jobChanged(job))
        fixture.model.handle(.jobChanged(fixture.job("a.zip", .failed, id: job.id, error: .invalidURL)))
        await fixture.time.advance(.seconds(1))
        #expect(fixture.desktop.menuBar.kind == .failed)
        fixture.desktop.mainWindowBecameKey()
        await fixture.time.advance(.seconds(1))
        #expect(fixture.desktop.menuBar.kind == .idle)
    }

    @Test func N8_dockMatchesTheSummaryAndClearsWhenIdle() async {
        #expect(DockState.make(QueueSummary()) == DockState())
        #expect(DockState.make(QueueSummary(running: 3, aggregateFraction: 0.5))
            == DockState(badge: "3", fraction: 0.5))
        #expect(DockState.make(QueueSummary(running: 1, aggregateFraction: .nan)).fraction == nil)
        #expect(DockState.make(QueueSummary(running: 1, aggregateFraction: 7)).fraction == 1)
        #expect(DockState.make(QueueSummary(queued: 4, waiting: 1, aggregateFraction: 0.2)) == DockState())

        let fixture = DesktopFixture()
        fixture.model.handle(.summary(QueueSummary(running: 2, aggregateFraction: 0.1)))
        fixture.model.handle(.summary(QueueSummary(running: 2, aggregateFraction: 0.2)))
        #expect(fixture.dock.shown == [DockState(badge: "2", fraction: 0.1)])
        await fixture.time.advance(.seconds(1))
        fixture.model.handle(.summary(QueueSummary()))
        await fixture.time.advance(.seconds(1))
        #expect(fixture.dock.shown == [DockState(badge: "2", fraction: 0.1), DockState(badge: "2", fraction: 0.2),
                                       DockState()])
    }

    @Test func dockMenuListsCommandsAndUpToFiveActiveNames() {
        let names = (1...7).map { "\($0).zip" }
        let items = DockMenu.items(activeNames: names)
        var commands: [DockMenu.Command] = []
        var listed: [String] = []
        for item in items {
            switch item {
            case .command(let command, _): commands.append(command)
            case .info(let name): listed.append(name)
            case .separator: break
            }
        }
        #expect(commands == [.newDownload, .addFromClipboard, .pauseAll, .resumeAll])
        #expect(listed == Array(names.prefix(5)))
        let menu = DockMenu.menu(items) { _ in }
        #expect(menu.items.filter { !$0.isEnabled && !$0.isSeparatorItem }.count == 5)
        #expect(DockMenu.items(activeNames: []).count == 5)
    }

    @Test func panelListsFiveActiveAndThreeFromTheLastDay() {
        let now = Date(timeIntervalSince1970: 1_000_000)
        let fixture = DesktopFixture()
        let running = (1...7).map { fixture.job("\($0).zip", .running) }
        let recent = [10.0, 30, 20, 40].map {
            fixture.job("done\($0).zip", .completed, completedAt: now.addingTimeInterval(-$0))
        }
        let old = fixture.job("old.zip", .completed, completedAt: now.addingTimeInterval(-90_000))
        let lists = MenuBarLists.make(running + [old] + recent, now: now)
        #expect(lists.active == running.prefix(5).map(\.id))
        #expect(lists.moreActive == 2)
        #expect(lists.recent == [recent[0].id, recent[2].id, recent[1].id])

        let rows = PanelRow.all(hasOffer: true, lists: lists)
        #expect(rows.first == .offer)
        #expect(rows.last == .quit)
        #expect(PanelRow.step(nil, by: 1, in: rows) == .offer)
        #expect(PanelRow.step(.offer, by: -1, in: rows) == .offer)
        #expect(PanelRow.step(.offer, by: 1, in: rows) == .active(lists.active[0]))
        #expect(PanelRow.step(.quit, by: 1, in: rows) == .quit)
    }

    @Test func N9_theToggleRegistersAndUnregisters() {
        let fixture = DesktopFixture()
        fixture.desktop.setLaunchAtLogin(true)
        #expect(fixture.login.registrations == 1)
        #expect(fixture.model.settings.launchAtLogin)
        #expect(fixture.desktop.loginItemMessage == nil)
        fixture.desktop.setLaunchAtLogin(false)
        #expect(fixture.login.removals == 1)
        #expect(!fixture.model.settings.launchAtLogin)
    }

    @Test func N9_aFailedRegistrationTurnsTheToggleOffAndSaysWhy() {
        let fixture = DesktopFixture()
        fixture.login.refuses = true
        fixture.desktop.setLaunchAtLogin(true)
        #expect(!fixture.model.settings.launchAtLogin)
        #expect(fixture.desktop.loginItemMessage == "Not in Applications.")
    }

    @Test func approvalIsAskedForAndARemovedItemTurnsTheToggleOff() {
        let fixture = DesktopFixture()
        fixture.login.needsApproval = true
        fixture.desktop.setLaunchAtLogin(true)
        #expect(fixture.model.settings.launchAtLogin)
        #expect(fixture.desktop.loginItemMessage != nil)
        fixture.login.status = .notRegistered
        fixture.desktop.syncLoginItem()
        #expect(!fixture.model.settings.launchAtLogin)
    }

    @Test func N9_aLoginLaunchIsRecognised() {
        func event(_ code: OSType?) -> NSAppleEventDescriptor {
            let event = NSAppleEventDescriptor(
                eventClass: kCoreEventClass, eventID: kAEOpenApplication, targetDescriptor: nil,
                returnID: AEReturnID(kAutoGenerateReturnID), transactionID: AETransactionID(kAnyTransactionID))
            if let code { event.setParam(NSAppleEventDescriptor(enumCode: code), forKeyword: keyAEPropData) }
            return event
        }
        #expect(LoginLaunch.isLoginItem(event(keyAELaunchedAsLogInItem)))
        #expect(!LoginLaunch.isLoginItem(event(nil)))
        #expect(!LoginLaunch.isLoginItem(nil))
    }

    @Test func N9_aLoginLaunchClosesTheWindowThatAppears() async {
        let fixture = DesktopFixture()
        fixture.desktop.suppressMainWindow()
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 10, height: 10), styleMask: [.titled, .closable],
                              backing: .buffered, defer: true)
        window.isReleasedWhenClosed = false
        var closed = false
        let observer = NotificationCenter.default.addObserver(
            forName: NSWindow.willCloseNotification, object: window, queue: nil) { _ in
            MainActor.assumeIsolated { closed = true }
        }
        defer { NotificationCenter.default.removeObserver(observer) }
        fixture.desktop.attach(window)
        await fixture.time.settle()
        #expect(closed)
        #expect(!fixture.desktop.mainWindowWasShown)
    }

    @Test func systemHooksAreOffWhenAskedForAndUnderTests() {
        #expect(SystemHooks.isDisabled([SystemHooks.variable: "1"]))
        #expect(SystemHooks.isDisabled(["XCTestConfigurationFilePath": "x"]))
        #expect(!SystemHooks.isDisabled([SystemHooks.variable: "0"]))
        #expect(!SystemHooks.isDisabled([:]))
        #expect(SystemHooks.isDisabled())
        let dependencies = DesktopDependencies.make()
        #expect(dependencies.pasteboard is InertPasteboard)
        #expect(dependencies.notifications is InertNotificationCentre)
        #expect(dependencies.loginItem is InertLoginItem)
    }
}
