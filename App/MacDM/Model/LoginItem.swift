import AppKit
import ServiceManagement

enum LoginItemStatus: Equatable {
    case notRegistered, enabled, requiresApproval, notFound
    /// Login items are switched off for this run; the setting is left as it is.
    case unavailable
}

@MainActor
protocol LoginItemControlling: AnyObject {
    var status: LoginItemStatus { get }
    func register() throws
    func unregister() throws
}

/// `SMAppService.mainApp` (spec/06 section 5).
final class SystemLoginItem: LoginItemControlling {
    var status: LoginItemStatus {
        switch SMAppService.mainApp.status {
        case .enabled: .enabled
        case .requiresApproval: .requiresApproval
        case .notRegistered: .notRegistered
        default: .notFound
        }
    }

    func register() throws { try SMAppService.mainApp.register() }
    func unregister() throws { try SMAppService.mainApp.unregister() }
}

final class InertLoginItem: LoginItemControlling {
    struct Off: LocalizedError {
        var errorDescription: String? { String(localized: "Login items are turned off in this development run.") }
    }

    var status: LoginItemStatus { .unavailable }
    func register() throws { throw Off() }
    func unregister() throws {}
}

enum LoginLaunch {
    /// Whether the event that opened the app says the system opened it as a login item.
    static func isLoginItem(_ event: NSAppleEventDescriptor?) -> Bool {
        guard let event, event.eventID == kAEOpenApplication else { return false }
        return event.paramDescriptor(forKeyword: keyAEPropData)?.enumCodeValue == keyAELaunchedAsLogInItem
    }
}
