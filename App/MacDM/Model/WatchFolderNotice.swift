import Foundation
import MacDMModels
import MacDMQueue

/// A file in the watch folder that was not added, or the folder that cannot be read.
struct WatchFolderNotice: Identifiable, Equatable {
    static let limit = 20

    let id = UUID()
    /// nil: the folder.
    var fileName: String?
    var message: String
    var date: Date

    var title: String { fileName ?? String(localized: "The watch folder cannot be read") }
}

extension AppModel {
    func watchFolderFailed(_ problem: WatchFolderProblem) {
        let notice = WatchFolderNotice(
            fileName: problem.fileName, message: NotificationService.hostsOnly(problem.error.message), date: RelativeClock.shared.now)
        watchFolderProblems = Array(([notice] + watchFolderProblems.filter { $0.fileName != notice.fileName }).prefix(WatchFolderNotice.limit))
        desktop?.notifications.watchFolderFailed(notice)
    }
}
