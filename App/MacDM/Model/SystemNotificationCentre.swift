import Foundation
import MacDMModels
import UserNotifications

/// What came back when the owner acted on a notification. `action` is nil for a click on its body.
struct NotificationResponse: Sendable, Equatable {
    var action: NotificationAction?
    var category: NotificationCategory?
    var jobID: Job.ID?
    var path: String?
    var offerID: UUID?
}

final class SystemNotificationCentre: NSObject, NotificationCentre, UNUserNotificationCenterDelegate {
    private let centre = UNUserNotificationCenter.current()
    var onResponse: (NotificationResponse) async -> Void = { _ in }

    /// Registers the buttons and the delegate. Neither asks the owner for anything, and both must be
    /// in place at launch for a click that started the app to arrive.
    override init() {
        super.init()
        centre.delegate = self
        centre.setNotificationCategories(Set(NotificationCategory.allCases.map { category in
            let actions = category.actions.map { action in
                UNNotificationAction(identifier: action.rawValue, title: action.title,
                                     options: action == .showInApp ? [.foreground] : [])
            }
            return UNNotificationCategory(identifier: category.rawValue, actions: actions, intentIdentifiers: [])
        }))
    }

    func authorization() async -> NotificationAuthorization {
        switch await centre.notificationSettings().authorizationStatus {
        case .notDetermined: .notDetermined
        case .denied: .denied
        default: .authorized
        }
    }

    func requestAuthorization() async -> Bool {
        (try? await centre.requestAuthorization(options: [.alert, .sound])) ?? false
    }

    func add(_ message: NotificationMessage) async {
        let content = UNMutableNotificationContent()
        content.title = message.title
        content.body = message.body
        content.categoryIdentifier = message.category.rawValue
        if message.sound { content.sound = .default }
        var info: [String: String] = [:]
        info["job"] = message.jobID?.uuidString
        info["path"] = message.path
        info["offer"] = message.offerID?.uuidString
        content.userInfo = info
        try? await centre.add(UNNotificationRequest(identifier: message.identifier, content: content, trigger: nil))
    }

    func remove(_ identifiers: [String]) {
        centre.removeDeliveredNotifications(withIdentifiers: identifiers)
        centre.removePendingNotificationRequests(withIdentifiers: identifiers)
    }

    nonisolated func userNotificationCenter(
        _ center: UNUserNotificationCenter, willPresent notification: UNNotification
    ) async -> UNNotificationPresentationOptions {
        // What should not be seen is never posted.
        [.banner, .list, .sound]
    }

    nonisolated func userNotificationCenter(
        _ center: UNUserNotificationCenter, didReceive response: UNNotificationResponse
    ) async {
        let identifier = response.actionIdentifier
        guard identifier != UNNotificationDismissActionIdentifier else { return }
        let content = response.notification.request.content
        let info = content.userInfo
        let value = NotificationResponse(
            action: NotificationAction(rawValue: identifier),
            category: NotificationCategory(rawValue: content.categoryIdentifier),
            jobID: (info["job"] as? String).flatMap(UUID.init(uuidString:)),
            path: info["path"] as? String,
            offerID: (info["offer"] as? String).flatMap(UUID.init(uuidString:)))
        await deliver(value)
    }

    private func deliver(_ response: NotificationResponse) async {
        await onResponse(response)
    }
}
