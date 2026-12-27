import Foundation
import MacDMModels
import Synchronization

/// Keeps the Mac from idle sleep (spec/04 section 5). Calls that change nothing are ignored.
protocol SleepPreventing: Sendable {
    func setSleepPrevented(_ prevented: Bool)
}

/// The system's activity assertion. The display may still sleep.
final class ProcessActivity: SleepPreventing {
    private final class Token: @unchecked Sendable {
        let value: any NSObjectProtocol
        init(_ value: any NSObjectProtocol) { self.value = value }
    }

    private let token = Mutex<Token?>(nil)

    func setSleepPrevented(_ prevented: Bool) {
        token.withLock { token in
            if prevented, token == nil {
                token = Token(ProcessInfo.processInfo.beginActivity(
                    options: [.userInitiated, .idleSystemSleepDisabled], reason: "Downloading"))
            } else if !prevented, let held = token {
                ProcessInfo.processInfo.endActivity(held.value)
                token = nil
            }
        }
    }

    deinit { setSleepPrevented(false) }
}

/// What the queue takes from the machine besides `SystemConditions`; tests replace it.
struct QueueEnvironment: Sendable {
    var now: @Sendable () -> Date = { Date.now }
    var calendar: @Sendable () -> Calendar = { Calendar.current }
    var sleep: any SleepPreventing = ProcessActivity()
    var streamingVideo = Features.streamingVideo
    /// `SystemActions.moveToTrash`. nil: data cannot be deleted.
    var trash: (@Sendable (URL) async throws -> Void)?
}
