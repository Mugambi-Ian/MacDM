import Foundation
import MacDMModels

enum QuitWording {
    static func message(active: Int, nonResumable: Int) -> String {
        var text = active == 1
            ? String(localized: "1 download is in progress. It will resume when you open MacDM again.")
            : String(localized: "\(active) downloads are in progress. They will resume when you open MacDM again.")
        if nonResumable == 1 {
            text += " " + String(localized: "1 download cannot be resumed and will restart.")
        } else if nonResumable > 1 {
            text += " " + String(localized: "\(nonResumable) downloads cannot be resumed and will restart.")
        }
        return text
    }
}

enum RemovalWording {
    static func title(_ count: Int) -> String {
        count == 1 ? String(localized: "Remove 1 download?") : String(localized: "Remove \(count) downloads?")
    }

    static func deleteTitle(_ jobs: [Job]) -> String {
        jobs.count == 1
            ? String(localized: "Move “\(jobs[0].name)” to the Trash and remove it from the list?")
            : String(localized: "Move the files of \(jobs.count) downloads to the Trash and remove them from the list?")
    }
}
