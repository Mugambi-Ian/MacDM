import Foundation
import MacDMModels
import Network

/// Network path, volumes, and free space from the system. System notifications are passed in by the
/// app, which can import AppKit.
public final class LiveSystemConditions: SystemConditions {
    private let events: AsyncStream<SystemEvent>

    public init(systemEvents: AsyncStream<SystemEvent>) {
        events = systemEvents
    }

    /// Each call watches the path anew, until its stream is dropped.
    public func networkUpdates() -> AsyncStream<NetworkState> {
        AsyncStream(bufferingPolicy: .bufferingNewest(1)) { continuation in
            let monitor = NWPathMonitor()
            monitor.pathUpdateHandler = { path in
                continuation.yield(NetworkState(satisfied: path.status == .satisfied,
                                                constrained: path.isConstrained, expensive: path.isExpensive))
            }
            continuation.onTermination = { _ in monitor.cancel() }
            monitor.start(queue: DispatchQueue(label: "macdm.network"))
        }
    }

    /// Whether the volume holding `path` is mounted. The folder itself need not exist yet.
    public func volumeAvailable(_ path: String) -> Bool {
        let parts = URL(filePath: path).standardizedFileURL.pathComponents
        guard parts.count > 2, parts[1] == "Volumes" else { return true }
        var volume = stat()
        var parent = stat()
        // An unmounted volume leaves nothing behind, or an empty folder on the parent's device.
        // The startup volume appears as a link to "/".
        guard lstat("/Volumes/\(parts[2])", &volume) == 0, lstat("/Volumes", &parent) == 0 else { return false }
        return volume.st_mode & S_IFMT == S_IFLNK || volume.st_dev != parent.st_dev
    }

    public func freeSpace(_ path: String) -> Int64? {
        guard volumeAvailable(path) else { return nil }
        var url = URL(filePath: path).standardizedFileURL
        while url.path(percentEncoded: false) != "/", !FileManager.default.fileExists(atPath: url.path(percentEncoded: false)) {
            url.deleteLastPathComponent()
        }
        let keys: Set<URLResourceKey> = [.volumeAvailableCapacityForImportantUsageKey, .volumeAvailableCapacityKey]
        guard let values = try? url.resourceValues(forKeys: keys) else { return nil }
        // The first counts space the system can purge, but is 0 on some kinds of volume.
        if let important = values.volumeAvailableCapacityForImportantUsage, important > 0 { return important }
        return values.volumeAvailableCapacity.map(Int64.init)
    }

    /// The app's notifications. There is one stream, for one subscriber.
    public func systemEvents() -> AsyncStream<SystemEvent> { events }
}
