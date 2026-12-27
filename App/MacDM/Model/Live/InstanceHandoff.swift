import AppKit
import MacDMModels
import MacDMStore

/// How a second copy of MacDM passes on what it was opened with (spec/02 section 4.4). The two share
/// the data directory, which only the owner can read: the links go into a file there, and a
/// notification without content says that it is waiting. An Apple event to the other copy would
/// need the owner's permission first.
enum InstanceHandoff {
    static let notification = Notification.Name("local.macdm.app.handoff")
    static let maximumFiles = 20
    static let maximumBytes = 1_000_000
    /// One left behind by a crash is not acted on much later.
    static let lifetime: TimeInterval = 60

    static func folder(_ paths: AppPaths) -> URL {
        paths.dataDirectory.appending(path: "handoff", directoryHint: .isDirectory)
    }

    /// An empty list asks the first copy to show itself.
    static func leave(_ urls: [URL], paths: AppPaths) throws {
        let folder = folder(paths)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        let data = try JSONEncoder().encode(urls.map(\.absoluteString))
        // Complete before it has the name that is looked for.
        let draft = folder.appending(path: ".\(UUID().uuidString)", directoryHint: .notDirectory)
        guard FileManager.default.createFile(atPath: draft.path(percentEncoded: false), contents: data,
                                             attributes: [.posixPermissions: 0o600]) else { throw CocoaError(.fileWriteUnknown) }
        try FileManager.default.moveItem(at: draft, to: folder.appending(path: "\(UUID().uuidString).json", directoryHint: .notDirectory))
    }

    /// Everything waiting, removed. nil when there was nothing.
    static func take(paths: AppPaths, now: Date = .now) -> [URL]? {
        let keys: [URLResourceKey] = [.contentModificationDateKey, .fileSizeKey, .isRegularFileKey]
        guard let files = try? FileManager.default.contentsOfDirectory(at: folder(paths), includingPropertiesForKeys: keys)
        else { return nil }
        var urls: [URL] = []
        var found = false
        for file in files.filter({ $0.pathExtension == "json" }).prefix(maximumFiles) {
            defer { try? FileManager.default.removeItem(at: file) }
            guard let values = try? file.resourceValues(forKeys: Set(keys)), values.isRegularFile == true,
                  let size = values.fileSize, size <= maximumBytes,
                  let written = values.contentModificationDate, abs(now.timeIntervalSince(written)) <= lifetime,
                  let data = try? Data(contentsOf: file),
                  let texts = try? JSONDecoder().decode([String].self, from: data) else { continue }
            found = true
            urls += texts.prefix(LinkInput.maximumLinks).compactMap(URL.init(string:))
        }
        return found ? urls : nil
    }
}

/// The first copy's side.
@MainActor
final class HandoffReceiver {
    private let paths: AppPaths
    private let received: ([URL]) -> Void
    private var token: (any NSObjectProtocol)?

    init(paths: AppPaths, received: @escaping ([URL]) -> Void) {
        self.paths = paths
        self.received = received
    }

    func start() {
        guard token == nil else { return }
        token = DistributedNotificationCenter.default().addObserver(
            forName: InstanceHandoff.notification, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.look() }
        }
        look()
    }

    /// Also called when the app comes to the front, which is what the other copy asks for.
    func look() {
        guard token != nil, let urls = InstanceHandoff.take(paths: paths) else { return }
        received(urls)
    }

    func stop() {
        token.map(DistributedNotificationCenter.default().removeObserver)
        token = nil
    }
}

/// The second copy's side: an application without a window, a queue, or a Dock icon that lives until
/// the system has told it what it was opened with.
@MainActor
final class SecondInstance: NSObject, NSApplicationDelegate {
    /// What a launch opens arrives before the launch has finished. This only covers a slow machine.
    static let patience = Duration.seconds(1)

    private let paths: AppPaths
    private var urls: [URL] = []

    init(paths: AppPaths) { self.paths = paths }

    static func run(paths: AppPaths) -> Never {
        let app = NSApplication.shared
        let instance = SecondInstance(paths: paths)
        app.delegate = instance
        app.setActivationPolicy(.prohibited)
        // The application holds its delegate weakly.
        withExtendedLifetime(instance) { app.run() }
        exit(0)
    }

    func application(_ application: NSApplication, open urls: [URL]) { self.urls += urls }

    func applicationDidFinishLaunching(_ notification: Notification) {
        Task {
            if urls.isEmpty { try? await Task.sleep(for: Self.patience) }
            finish()
        }
    }

    private func finish() {
        try? InstanceHandoff.leave(urls, paths: paths)
        DistributedNotificationCenter.default().postNotificationName(
            InstanceHandoff.notification, object: nil, userInfo: nil, deliverImmediately: true)
        // The lock's holder, not just any MacDM: another may run on a data directory of its own.
        if let pid = SingleInstanceLock.holder(paths: paths) { NSRunningApplication(processIdentifier: pid)?.activate() }
        exit(0)
    }
}
