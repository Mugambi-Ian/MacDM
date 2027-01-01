import Foundation
import MacDMModels

/// What went wrong, and what to do about it.
struct AppAlert: Equatable {
    var title: String
    var detail: String
}

extension AppAlert {
    /// Several at once are told in one alert.
    init?(_ notices: [LaunchNotice]) {
        guard let first = notices.first?.alert else { return nil }
        self = notices.count == 1 ? first : AppAlert(
            title: String(localized: "Some of MacDM’s data was damaged"),
            detail: notices.map { "\($0.alert.title). \($0.alert.detail)" }.joined(separator: "\n\n"))
    }
}

extension TorrentFilesError {
    /// The message and what to do next.
    var advice: String {
        let next = switch self {
        case .notAvailable: String(localized: "Try again in a moment.")
        case .cancelled: ""
        case .invalidName: String(localized: "Choose another name.")
        case .nameTaken: String(localized: "Choose another name or another folder.")
        case .folderMissing: String(localized: "Choose another folder.")
        case .filesMissing: String(localized: "Choose the folder that holds them, or download them again.")
        case .diskFull: String(localized: "Free some space, or choose another folder.")
        case .permissionDenied: String(localized: "Choose another folder, or change its permissions in Finder.")
        case .disk: String(localized: "Check the disk, then try again.")
        case .fileMissing: String(localized: "Download it again, or remove it from the list.")
        case .folderKept: String(localized: "Make a folder inside it instead.")
        }
        return next.isEmpty ? message : "\(message) \(next)"
    }
}
