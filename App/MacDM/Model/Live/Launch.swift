import AppKit
import MacDMModels
import MacDMStore

/// What has to be true of the process before the model is made.
@MainActor
enum Launch {
    private static var lock: SingleInstanceLock?

    /// Files and sockets the process may have open: 64 connections for each of many downloads, with
    /// their part files. The system starts an app with 256.
    static let wantedDescriptors: rlim_t = 8_192

    @discardableResult
    static func raiseDescriptorLimit() -> rlim_t {
        var limit = rlimit()
        guard getrlimit(RLIMIT_NOFILE, &limit) == 0 else { return 0 }
        let wanted = min(wantedDescriptors, limit.rlim_max)
        guard limit.rlim_cur < wanted else { return limit.rlim_cur }
        let before = limit.rlim_cur
        limit.rlim_cur = wanted
        return setrlimit(RLIMIT_NOFILE, &limit) == 0 ? wanted : before
    }

    /// Two copies of MacDM must not write the same files (spec/02 section 4.4). If another has this
    /// data directory it comes to the front, and this one ends.
    static func takeInstanceLock(paths: AppPaths) {
        do {
            guard let taken = try SingleInstanceLock(paths: paths) else {
                let own = ProcessInfo.processInfo.processIdentifier
                NSRunningApplication.runningApplications(withBundleIdentifier: Bundle.main.bundleIdentifier ?? "")
                    .first { $0.processIdentifier != own }?
                    .activate()
                exit(0)
            }
            lock = taken
        } catch {
            // The data directory cannot be used; loading the list says so in the window.
        }
    }
}
