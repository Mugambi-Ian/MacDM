import Foundation
import MacDMModels
import MacDMTorrent
import Observation

/// What Settings > Torrents shows of the running client.
@Observable @MainActor
final class TorrentSettingsModel {
    @ObservationIgnored let app: AppModel
    private(set) var forwarding: PortForwardingStatus?
    private(set) var blocklist = BlocklistStatus()
    private(set) var banned: [BannedPeer] = []
    private(set) var statistics: TorrentStatistics?
    /// Why the last import failed. A failed download is in `blocklist.lastError`.
    private(set) var importProblem: String?
    private(set) var isUpdating = false

    init(app: AppModel) { self.app = app }

    /// Once a second while the page is open.
    func refresh() async {
        let queue = app.queue
        let new = (await queue.portForwarding(), await queue.blocklistStatus(), await queue.bannedPeers(), await queue.torrentStatistics())
        if forwarding != new.0 { forwarding = new.0 }
        if blocklist != new.1 { blocklist = new.1 }
        if banned != new.2 { banned = new.2 }
        if statistics != new.3 { statistics = new.3 }
    }

    // MARK: Watch folder

    func chooseWatchFolder() async {
        let current = app.settings.torrentWatchFolder
        guard let folder = await app.system.choose(FileChoice(
            kind: .folder, prompt: String(localized: "Choose"), directory: current.isEmpty ? nil : current)) else { return }
        app.watchFolderProblems = []
        app.setting(\.torrentWatchFolder).wrappedValue = folder.plainPath
    }

    func turnOffWatchFolder() {
        app.watchFolderProblems = []
        app.setting(\.torrentWatchFolder).wrappedValue = ""
    }

    // MARK: Blocklist

    /// Returns what is wrong when nothing was saved. Empty: only imported lists.
    func setBlocklistAddress(_ text: String) -> String? {
        let text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard text.isEmpty || URL(string: text).map({ $0.isWebURL && $0.host()?.isEmpty == false }) == true else {
            return BlocklistError.invalidAddress.message
        }
        app.setting(\.torrentBlocklistURL).wrappedValue = text
        return nil
    }

    func importBlocklist() async {
        guard let file = await app.system.choose(FileChoice(kind: .file, prompt: String(localized: "Import"))) else { return }
        isUpdating = true
        defer { isUpdating = false }
        importProblem = nil
        do throws(BlocklistError) { try await app.queue.importBlocklist(file) } catch { importProblem = error.message }
        await refresh()
    }

    func updateBlocklist() async {
        isUpdating = true
        defer { isUpdating = false }
        importProblem = nil
        // The client has to know the address that was just typed.
        await app.settingsSave?.value
        do throws(BlocklistError) { try await app.queue.refreshBlocklist() } catch { importProblem = error.message }
        await refresh()
    }

    func removeBlocklist() async {
        importProblem = nil
        await app.queue.removeBlocklist()
        await refresh()
    }

    var blocklistLines: [String] {
        Self.describe(blocklist, isEnabled: app.settings.torrentBlocklistEnabled, now: RelativeClock.shared.now) + [importProblem].compactMap(\.self)
    }

    /// Says what is blocked now, first.
    static func describe(_ status: BlocklistStatus, isEnabled: Bool, now: Date) -> [String] {
        var lines: [String] = []
        if isEnabled, status.refusesEverybody {
            lines.append(String(localized: "The stored blocklist cannot be read, so torrents connect to nobody. Import or update the list, or turn the blocklist off."))
        } else if status.isBusy {
            lines.append(String(localized: "Reading the blocklist…"))
        } else if status.rangeCount == 0 {
            lines.append(isEnabled ? String(localized: "There is no blocklist yet, so nobody is blocked.") : String(localized: "There is no blocklist."))
        } else if !isEnabled {
            lines.append(String(localized: "The blocklist is off, so nobody is blocked."))
        }
        if status.rangeCount > 0 {
            var parts = [String(localized: "\(status.rangeCount) address ranges")]
            if status.ignoredLines > 0 { parts.append(String(localized: "ignored lines: \(status.ignoredLines)")) }
            if let date = status.updatedAt { parts.append(String(localized: "from \(Format.relative(date, now: now))")) }
            lines.append(parts.joined(separator: ", "))
        }
        if let error = status.lastError {
            lines.append(error.message)
            // A stored list that cannot be read is not in use. A failed download leaves the old one in use.
            if isEnabled, !status.refusesEverybody, ![.notReachable, .invalidAddress, .cannotSave].contains(error) {
                lines.append(String(localized: "Some or all of the listed addresses may not be blocked until a list is imported or updated."))
            }
        }
        return lines
    }

    // MARK: Banned peers, statistics

    func unban(_ addresses: Set<String>) async {
        for address in addresses { await app.queue.unban(address) }
        await refresh()
    }

    func resetStatistics() async {
        await app.queue.resetTorrentStatistics()
        await refresh()
    }

    struct StatisticsLine: Identifiable, Equatable {
        var title: String
        var session: String
        var total: String
        var id: String { title }
    }

    var statisticsLines: [StatisticsLine] {
        guard let statistics else { return [] }
        func line(_ title: String, _ text: (TorrentStatistics.Totals) -> String) -> StatisticsLine {
            StatisticsLine(title: title, session: text(statistics.session), total: text(statistics.allTime))
        }
        return [
            line(String(localized: "Downloaded")) { Format.bytes($0.downloadedBytes) },
            line(String(localized: "Uploaded")) { Format.bytes($0.uploadedBytes) },
            line(String(localized: "Ratio")) { Format.ratio($0.ratio) },
            line(String(localized: "Time active")) {
                $0.activeSeconds >= 1 && $0.activeSeconds < 1e10 ? Format.timeLeft(.seconds($0.activeSeconds)) : Format.none
            },
            line(String(localized: "Torrents added")) { $0.added.formatted() },
            line(String(localized: "Torrents completed")) { $0.completed.formatted() },
        ]
    }
}
