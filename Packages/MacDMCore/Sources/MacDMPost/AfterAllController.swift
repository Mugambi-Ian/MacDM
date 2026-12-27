import Foundation
import MacDMModels

/// Sleep, shut down, or quit once everything is done, after a countdown the owner can cancel
/// (spec/09 section 7).
public actor AfterAllController {
    public enum Event: Sendable, Equatable {
        case countdown(AfterAll, secondsLeft: Int)
        case cancelled
        /// The countdown ran out and the setting has been put back to `.none`; anyone holding a copy
        /// of the settings must do the same. `.cancelled` still follows if something starts before
        /// the action is taken.
        case fired(AfterAll)
        /// macOS refused permission to shut down.
        case denied
        /// The action could not be carried out.
        case failed(AfterAll)
    }

    private let settings: any SettingsStoring
    private let system: any SystemActions
    private let clock: any Clock<Duration>

    private var statuses: [Job.ID: JobStatus] = [:]
    private var completedSinceTrigger = false
    /// Changes whenever a countdown starts or is called off, so that an old one cannot fire.
    private var generation = 0
    private var countdown: Task<Void, Never>?
    private var subscribers: [UUID: AsyncStream<Event>.Continuation] = [:]
    private var queueFinished: (@Sendable () async -> Void)?
    private var willAct: (@Sendable () async -> Void)?

    public init(settings: any SettingsStoring, system: any SystemActions, clock: any Clock<Duration>) {
        self.settings = settings
        self.system = system
        self.clock = clock
    }

    public func events() -> AsyncStream<Event> {
        let (stream, continuation) = AsyncStream<Event>.makeStream()
        let key = UUID()
        subscribers[key] = continuation
        continuation.onTermination = { [weak self] _ in
            Task { await self?.unsubscribe(key) }
        }
        return stream
    }

    /// Called each time the queue finishes, whatever the setting. For the `queue.finished` webhook.
    public func onQueueFinished(_ handler: @escaping @Sendable () async -> Void) { queueFinished = handler }

    /// Awaited just before the Mac sleeps, shuts down, or the app quits: flush notifications here.
    public func beforeActing(_ handler: @escaping @Sendable () async -> Void) { willAct = handler }

    /// Feed it the queue's events.
    public func handle(_ event: QueueEvent) async {
        switch event {
        case .jobChanged(let job): changed(job)
        case .jobRemoved(let id): statuses[id] = nil
        case .progress, .activity, .summary: break
        }
    }

    public func cancel() async { abort() }

    // MARK: Deciding

    private static func isActive(_ status: JobStatus) -> Bool {
        switch status {
        case .queued, .running, .waiting, .processing: true
        case .paused, .completed, .failed: false
        }
    }

    private var anyActive: Bool { statuses.values.contains(where: Self.isActive) }

    private func changed(_ job: Job) {
        let old = statuses[job.id]
        let wasBusy = anyActive
        statuses[job.id] = job.status
        // Anything new, and anything that starts again, is the owner not being done after all.
        if old == nil || (Self.isActive(job.status) && old.map(Self.isActive) == false) { abort() }
        guard let old, old != job.status else { return }
        if job.status == .completed { completedSinceTrigger = true }
        // Only an end finishes the queue: pausing the last download does not.
        guard wasBusy, !anyActive, job.status == .completed || job.status == .failed, completedSinceTrigger else {
            return
        }
        completedSinceTrigger = false
        finished()
    }

    private func finished() {
        abort()
        let generation = generation
        let handler = queueFinished
        if let handler { Task { await handler() } }
        countdown = Task { await self.count(generation) }
    }

    private func abort() {
        generation += 1
        guard countdown != nil else { return }
        countdown?.cancel()
        countdown = nil
        if isCounting {
            isCounting = false
            emit(.cancelled)
        }
    }

    /// A countdown has been announced and not yet ended.
    private var isCounting = false

    static func seconds(for action: AfterAll) -> Int { action == .quit ? 10 : 60 }

    private func count(_ generation: Int) async {
        let action = (try? await settings.load())?.afterAllDownloads ?? .none
        guard generation == self.generation, action != .none else { return }
        isCounting = true
        for left in stride(from: Self.seconds(for: action), to: 0, by: -1) {
            emit(.countdown(action, secondsLeft: left))
            do { try await clock.sleep(for: .seconds(1)) } catch { return }
            guard generation == self.generation else { return }
        }
        await fire(action, generation)
    }

    private func fire(_ action: AfterAll, _ generation: Int) async {
        // Switched off or changed during the countdown.
        let current = (try? await settings.load())?.afterAllDownloads
        guard generation == self.generation else { return }
        guard current == action, !anyActive else { return abort() }
        // One shot, and stored before acting: a Mac that wakes must not sleep again by itself.
        do {
            try await settings.update { $0.afterAllDownloads = .none }
        } catch {
            return abort()
        }
        emit(.fired(action))
        await willAct?()
        // The last look: the owner may have added something while this was getting ready.
        guard generation == self.generation, !anyActive else { return abort() }
        isCounting = false
        countdown = nil
        do {
            switch action {
            case .none: break
            case .quit: await system.quit()
            case .sleep: try await system.sleep()
            case .shutDown: try await system.shutDown()
            }
        } catch let error as JobError where error.code == "automationDenied" {
            emit(.denied)
        } catch {
            emit(.failed(action))
        }
    }

    private func emit(_ event: Event) {
        for continuation in subscribers.values { continuation.yield(event) }
    }

    private func unsubscribe(_ key: UUID) {
        subscribers[key] = nil
    }
}
