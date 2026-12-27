import Foundation
import MacDMModels

extension AppModel {
    func revealDataFolder() {
        let folder = support.paths.dataDirectory
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true,
                                                 attributes: [.posixPermissions: 0o700])
        system.reveal([folder])
    }

    func diagnostics() async -> Diagnostics {
        Diagnostics(settings: settings, jobs: await queue.allJobs(),
                    appVersion: Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "",
                    systemVersion: ProcessInfo.processInfo.operatingSystemVersionString)
    }
}
