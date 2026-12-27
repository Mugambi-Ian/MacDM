import AppKit
import MacDMModels
import MacDMQueue

extension LiveSystemConditions {
    /// Live conditions fed by the sleep, wake, volume, clock, and time-zone notifications.
    static func observingWorkspace() -> LiveSystemConditions {
        LiveSystemConditions(systemEvents: workspaceEvents())
    }

    private static func workspaceEvents() -> AsyncStream<SystemEvent> {
        AsyncStream { continuation in
            let workspace = NSWorkspace.shared.notificationCenter
            let sources: [(NotificationCenter, Notification.Name, SystemEvent)] = [
                (workspace, NSWorkspace.willSleepNotification, .willSleep),
                (workspace, NSWorkspace.didWakeNotification, .didWake),
                (workspace, NSWorkspace.didMountNotification, .volumesChanged),
                (workspace, NSWorkspace.didUnmountNotification, .volumesChanged),
                (workspace, NSWorkspace.didRenameVolumeNotification, .volumesChanged),
                (.default, .NSSystemClockDidChange, .clockChanged),
                (.default, .NSSystemTimeZoneDidChange, .timeZoneChanged),
            ]
            let observers = sources.map { center, name, event in
                let token = center.addObserver(forName: name, object: nil, queue: nil) { _ in
                    continuation.yield(event)
                }
                return Observer(center: center, token: token)
            }
            continuation.onTermination = { _ in
                for observer in observers { observer.center.removeObserver(observer.token) }
            }
        }
    }

    /// `NotificationCenter` may be used from any thread; its tokens are not marked `Sendable`.
    private struct Observer: @unchecked Sendable {
        let center: NotificationCenter
        let token: any NSObjectProtocol
    }
}
