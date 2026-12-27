import AppKit
import MacDMModels
import MacDMPost
import Observation

/// What follows from the queue's events that no single download's pipeline covers: the command and
/// webhook for a failed download, the `queue.finished` webhook, the countdown to sleep, shut down,
/// or quit (spec/09 sections 6 and 7), and the "Extracted" notification.
@Observable @MainActor
final class AfterAllCoordinator {
    struct Countdown: Equatable {
        var action: AfterAll
        var secondsLeft: Int
    }

    /// Shows the countdown with a Cancel button. Returns true when Cancel was pressed; returns false
    /// when the task is cancelled.
    typealias Alert = @MainActor (_ action: AfterAll) async -> Bool

    private(set) var countdown: Countdown?

    @ObservationIgnored let controller: AfterAllController
    @ObservationIgnored private let actions: PostActions
    @ObservationIgnored private let notifications: NotificationService
    @ObservationIgnored var presentAlert: Alert = AfterAllAlert.ask
    /// The setting was used up, so the app's copy must say so too.
    @ObservationIgnored var settingWasReset: () -> Void = {}
    @ObservationIgnored var tell: (AppAlert) -> Void = { _ in }
    @ObservationIgnored private var statuses: [Job.ID: JobStatus] = [:]
    @ObservationIgnored private var alert: Task<Void, Never>?
    @ObservationIgnored private var tasks: [Task<Void, Never>] = []

    init(controller: AfterAllController, actions: PostActions, notifications: NotificationService) {
        self.controller = controller
        self.actions = actions
        self.notifications = notifications
    }

    /// Connects everything for the running app. Keep the result for as long as the app runs.
    static func install(model: AppModel, settings: any SettingsStoring, secrets: any SecretStoring,
                        system: any SystemActions, queue: any QueueFacade) -> AfterAllCoordinator? {
        guard let desktop = model.desktop else { return nil }
        let coordinator = AfterAllCoordinator(
            controller: AfterAllController(settings: settings, system: system, clock: ContinuousClock()),
            actions: PostActions(settings: { (try? await settings.load()) ?? Settings() }, secrets: secrets),
            notifications: desktop.notifications)
        coordinator.settingWasReset = { [weak model] in model?.updateSettings { $0.afterAllDownloads = .none } }
        coordinator.tell = { [weak model] in model?.alert = $0 }
        desktop.cancelSleep = { [weak coordinator] in coordinator?.cancel() }
        coordinator.start { await queue.events() }
        return coordinator
    }

    func start(_ events: @escaping @MainActor () async -> AsyncStream<QueueEvent>) {
        tasks.append(Task { [weak self, controller, actions, notifications] in
            await controller.onQueueFinished { _ = await actions.queueFinished() }
            await controller.beforeActing { [weak self] in
                // Before anything acts, so the app never holds the used-up setting.
                await self?.resetSetting()
                await notifications.flush()
                await notifications.settle()
            }
            let states = await controller.events()
            self?.tasks.append(Task { [weak self] in
                for await event in states { self?.handle(event) }
            })
            for await event in await events() {
                self?.note(event)
                await controller.handle(event)
            }
        })
    }

    private func resetSetting() { settingWasReset() }

    func stop() {
        tasks.forEach { $0.cancel() }
        tasks = []
        alert?.cancel()
    }

    func cancel() {
        Task { [controller] in await controller.cancel() }
    }

    /// The command and webhook of a download that has just failed.
    private func note(_ event: QueueEvent) {
        switch event {
        case .jobChanged(let job):
            let old = statuses.updateValue(job.status, forKey: job.id)
            guard job.status == .failed, let old, old != .failed else { return }
            Task { [actions] in _ = await actions.jobFailed(job) }
        case .jobRemoved(let id): statuses[id] = nil
        case .progress, .activity, .summary: break
        }
    }

    private func handle(_ event: AfterAllController.Event) {
        switch event {
        case .countdown(let action, let secondsLeft):
            let isNew = countdown == nil
            countdown = Countdown(action: action, secondsLeft: secondsLeft)
            guard isNew else { return }
            notifications.sleepCountdown(action)
            alert = Task { [weak self, presentAlert] in
                if await presentAlert(action), !Task.isCancelled { self?.cancel() }
            }
        case .cancelled, .fired:
            end()
        case .denied:
            tell(AppAlert(title: String(localized: "MacDM may not shut down your Mac"),
                          detail: String(localized: "Allow it in System Settings > Privacy & Security > Automation, under MacDM, then choose the action again.")))
        case .failed:
            tell(AppAlert(title: String(localized: "The action after all downloads failed"),
                          detail: String(localized: "Your downloads are finished. Put your Mac to sleep or shut it down from the Apple menu.")))
        }
    }

    private func end() {
        countdown = nil
        alert?.cancel()
        alert = nil
        notifications.cancelSleepCountdown()
    }
}

@MainActor
enum AfterAllAlert {
    static func ask(_ action: AfterAll) async -> Bool {
        guard !SystemHooks.isDisabled() else { return false }
        NSApp.requestUserAttention(.criticalRequest)
        // Only a sheet: a modal window would hold up everything, the countdown's own events included.
        guard let window = NSApp.windows.first(where: { $0.isVisible && $0.canBecomeMain }) else { return false }
        return await alert(action).answer(on: window) == .alertFirstButtonReturn
    }

    static func alert(_ action: AfterAll) -> NSAlert {
        let alert = NSAlert()
        alert.messageText = switch action {
        case .shutDown: String(localized: "Your Mac will shut down in 60 seconds.")
        case .quit: String(localized: "MacDM will quit in 10 seconds.")
        case .sleep, .none: String(localized: "Your Mac will sleep in 60 seconds.")
        }
        alert.informativeText = String(localized: "All downloads are finished. Adding a download also cancels this.")
        alert.addButton(withTitle: String(localized: "Cancel"))
        return alert
    }
}
