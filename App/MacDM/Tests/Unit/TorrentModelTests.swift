import Foundation
import MacDMModels
import MacDMTorrent
import SwiftUI
import Testing
@testable import MacDM

private let hash = String(repeating: "a1", count: 20)

/// The torrent parts of the app's model that need no torrent client.
@MainActor
struct TorrentModelTests {
    private func torrent(_ status: JobStatus = .completed, seeding: SeedingState = .notStarted, isPrivate: Bool = false,
                         magnet: String? = nil, files: [TorrentFile] = [TorrentFile(path: ["a"], length: 100)]) -> Job {
        Job(kind: .torrent, name: "My file", sources: [Source(url: URL(filePath: "/nonexistent/x.torrent"))],
            destinationDirectory: "/nonexistent", finalPath: status == .completed ? "/nonexistent/My file" : nil, totalBytes: 100,
            status: status,
            torrent: TorrentState(infoHash: hash, magnet: magnet, isPrivate: isPrivate, files: files,
                                  trackers: [["http://t.example.com/key/announce"]], seeding: seeding))
    }

    // MARK: Files

    @Test func theFileOutlineFollowsTheFolders() throws {
        let files = TorrentFiles([TorrentFile(path: ["b.txt"], length: 5), TorrentFile(path: ["d", "x", "1"], length: 10),
                                  TorrentFile(path: ["d", "2"], length: 20), TorrentFile(path: ["a.txt"], length: 1)])
        #expect(files.tree.map(\.name) == ["d", "a.txt", "b.txt"])
        let folder = files.tree[0]
        #expect(folder.length == 30 && folder.indices == [1, 2] && folder.children?.map(\.name) == ["x", "2"])
        #expect(files.selectedBytes == 36 && files.mark(folder) == .all)

        files.setWanted(false, try #require(folder.children?.last))
        #expect(files.mark(folder) == .some && files.selectedBytes == 16 && files.selectedCount == 3)
        files.setPriority(1, try #require(folder.children?.first))
        #expect(files.priority(folder) == nil && files.files[1].priority == 1)
        files.setWanted(false, folder)
        #expect(files.mark(folder) == .none)
        files.setAll(wanted: true)
        #expect(files.selectedCount == 4)
    }

    /// Lengths come from the torrent.
    @Test func hugeAndDeepFilesDoNotOverflow() {
        let deep = Array(repeating: "d", count: 300)
        let files = TorrentFiles([TorrentFile(path: ["x", "a"], length: .max), TorrentFile(path: ["x", "b"], length: .max),
                                  TorrentFile(path: deep, length: 1), TorrentFile(path: [], length: 1)])
        #expect(files.selectedBytes == .max)
        var depth = 0
        var level = files.tree
        while let next = level.first(where: { $0.name == "d" })?.children {
            level = next
            depth += 1
        }
        #expect(depth <= 25)
    }

    @Test func seedingChoicesRoundTripAndStayInRange() {
        for policy in [SeedPolicy.stopWhenComplete, .untilRatio(1.5), .untilMinutes(90), .forever] {
            #expect(SeedingChoice(policy).policy == policy)
        }
        #expect(SeedingChoice(nil).policy == nil)
        var choice = SeedingChoice(.untilRatio(.nan))
        #expect(choice.policy == .untilRatio(1))
        choice.ratio = -4
        #expect(choice.policy == .untilRatio(0.1))
        #expect(SeedingChoice(.untilMinutes(0)).policy == .untilMinutes(1))
    }

    // MARK: Links

    @Test func magnetsAndTorrentFilesAreInput() throws {
        let magnet = "magnet:?xt=urn:btih:\(hash)&tr=http%3A%2F%2Ft.example.com%2Fannounce"
        let parsed = AddForm.parse("\(magnet)\nfile:///nonexistent/a.torrent\nfile:///etc/passwd\nhttps://a.example.com/b.zip")
        #expect(parsed.urls.map(\.scheme) == ["magnet", "file", "https"] && parsed.invalid == ["file:///etc/passwd"])
        #expect(LinkInput.urls(inData: Data("a \(magnet), b".utf8), pathExtension: "txt").map(\.absoluteString) == [magnet])
        #expect(ServiceProvider.urls(objects: [], text: "x \(magnet)").count == 1)
        #expect(NotificationService.hostsOnly("Failed: \(magnet)").contains("t.example.com") == false)

        // The trackers inside a magnet link are never downloads of their own.
        let raw = "magnet:?xt=urn:btih:\(hash)&tr=http://t.example.com/announce"
        #expect(URLExtraction.links(in: raw).count == 1 && URLExtraction.urls(in: raw).isEmpty)
        #expect(URLExtraction.links(in: "https://a.example.com/?u=magnet:?xt=urn:btih:\(hash)").map(\.scheme) == ["https"])
        #expect(URLExtraction.links(in: "magnet:?dn=nothing").isEmpty)
    }

    @Test func aPageMayNotNameAFileOnThisMac() {
        #expect(MacDMLink.parse(URL(string: "macdm://add?url=file:///nonexistent/a.torrent")!) == nil)
        #expect(MacDMLink.parse(URL(string: "macdm://add?url=magnet%3A%3Fxt%3Durn%3Abtih%3A\(hash)")!) != nil)
    }

    @Test func copyingAMagnetLink() {
        let made = torrent().magnetLink
        #expect(made == "magnet:?xt=urn:btih:\(hash)&dn=My%20file&tr=http%3A%2F%2Ft.example.com%2Fkey%2Fannounce")
        // The address of a private tracker is the owner's own.
        #expect(torrent(isPrivate: true).magnetLink == "magnet:?xt=urn:btih:\(hash)&dn=My%20file")
        #expect(torrent(magnet: "magnet:?given").magnetLink == "magnet:?given")
        var version2 = torrent(isPrivate: true)
        let long = String(repeating: "0f", count: 32)
        version2.torrent?.infoHashV2 = long
        version2.torrent?.metaVersion = .hybrid
        #expect(version2.magnetLink == "magnet:?xt=urn:btih:\(hash)&xt=urn:btmh:1220\(long)&dn=My%20file")
        version2.torrent?.infoHash = String(long.prefix(40))
        version2.torrent?.metaVersion = .v2
        #expect(version2.magnetLink == "magnet:?xt=urn:btmh:1220\(long)&dn=My%20file")

        let fixture = Fixture()
        let job = torrent()
        fixture.show([job])
        fixture.model.perform(.copyInfoHash, on: [job.id])
        #expect(fixture.system.copied == hash)
        fixture.model.perform(.copyMagnet, on: [job.id])
        #expect(fixture.system.copied == made)
    }

    // MARK: Rows, menus, columns

    @Test func torrentCommandsFollowTheState() {
        func enabled(_ job: Job) -> Set<JobAction> {
            Set(JobAction.allCases.filter { $0.isEnabled(for: [ActionItem(job)]) })
        }
        let done = enabled(torrent())
        #expect(done.isSuperset(of: [.stopSeeding, .copyMagnet, .copyInfoHash, .recheck, .reannounce, .removeAndDelete]))
        #expect(done.isDisjoint(with: [.startSeeding, .chooseFiles, .verify, .extract, .updateLink, .addMirror]))
        #expect(enabled(torrent(seeding: .stopped(.byOwner))).contains(.startSeeding))
        #expect(enabled(torrent(.running)).isSuperset(of: [.chooseFiles, .reannounce, .pause]))
        #expect(enabled(torrent(.running)).isDisjoint(with: [.connections, .updateLink]))
        let web = Fixture().job("a.zip")
        #expect(enabled(web).isDisjoint(with: [.stopSeeding, .startSeeding, .chooseFiles, .copyMagnet, .recheck, .reannounce]))
    }

    @Test func aRowSaysWhatTheTorrentIsDoing() {
        func note(_ status: JobStatus, _ activity: TorrentActivity) -> String? {
            JobRow(job: torrent(status), activity: JobActivity(torrent: activity)).statusNote
        }
        #expect(note(.running, TorrentActivity(phase: .gettingMetadata)) == "Getting torrent information…")
        #expect(note(.running, TorrentActivity(phase: .checking(0.42)))?.hasPrefix("Checking files… 42") == true)
        #expect(note(.running, TorrentActivity(phase: .downloading)) == "No peers")
        #expect(note(.running, TorrentActivity(phase: .downloading, peersConnected: 2)) == nil)
        #expect(note(.completed, TorrentActivity(phase: .seeding, ratio: 0.64)) == "Seeding — ratio \(0.64.formatted())")
        #expect(note(.completed, TorrentActivity(phase: .seeding, isQueuedForSeeding: true)) == "Waiting to seed")
        #expect(Format.peers(TorrentActivity(phase: .seeding, peersConnected: 12, peersKnown: 87)) == "12 of 87")
    }

    /// The client reports its state every few seconds, which must not blank the row's numbers.
    @Test func aJobChangeKeepsTheNumbersWhileItGoesOn() {
        let fixture = Fixture()
        var job = torrent()
        fixture.show([job])
        let activity = JobActivity(torrent: TorrentActivity(phase: .seeding, uploadBytesPerSecond: 5))
        fixture.model.handle(.activity(job.id, activity))
        job.torrent?.uploadedBytes = 50
        fixture.model.handle(.jobChanged(job))
        #expect(fixture.model.boxes[job.id]?.row.activity == activity)
        job.status = .queued
        fixture.model.handle(.jobChanged(job))
        #expect(fixture.model.boxes[job.id]?.row.activity == JobActivity())
    }

    @Test func theSidebarFiltersTorrentsAndSeeding() {
        let fixture = Fixture()
        let seeding = torrent(), stopped = torrent(seeding: .stopped(.policyMet)), web = fixture.job("a.zip")
        fixture.show([seeding, stopped, web])
        fixture.model.sidebar = .torrents
        #expect(Set(fixture.model.visible.map(\.id)) == [seeding.id, stopped.id])
        fixture.model.sidebar = .seeding
        #expect(fixture.model.visible.map(\.id) == [seeding.id] && fixture.model.badges[.seeding] == 1)
        var running = torrent(), paused = torrent(), failed = torrent()
        (running.status, paused.status, failed.status) = (.running, .paused, .failed)
        fixture.show([running, paused, failed])
        for (item, job) in [(SidebarItem.torrentsDownloading, running), (.torrentsPaused, paused), (.torrentsFailed, failed)] {
            fixture.model.sidebar = item
            #expect(fixture.model.visible.map(\.id) == [job.id] && fixture.model.badges[item] == 1)
        }
        // The shortcuts that were there keep their numbers.
        #expect(SidebarItem.filters.prefix(7) == [.all, .active, .queued, .completed, .failed, .torrents, .seeding])
        draw(Sidebar(model: fixture.model))
        #expect(SidebarItem(rawValue: SidebarItem.search.rawValue) == .search && !SidebarItem.search.showsDownloads)
    }

    @Test func torrentColumnsAreHiddenUntilAskedFor() {
        for column in [SortColumn.seeds, .peers, .ratio, .uploaded, .uploadSpeed, .downloadLimit, .tracker, .completedOn] {
            #expect(!TableColumnID.isDefaultVisible(column) && !TableColumnID.title(column).isEmpty)
        }
        let few = JobRow(job: torrent(), activity: JobActivity(torrent: TorrentActivity(phase: .seeding, ratio: 0.2, seedsConnected: 1)))
        let many = JobRow(job: torrent(), activity: JobActivity(torrent: TorrentActivity(phase: .seeding, ratio: 2, seedsConnected: 9)))
        var slow = few, first = few
        slow.job.speedLimit = 1_000
        slow.job.completedAt = Date(timeIntervalSince1970: 5)
        first.job.completedAt = Date(timeIntervalSince1970: 1)
        slow.job.torrent?.trackers = [["https://t.example.com/secretkey/announce"]]
        #expect(slow.trackerHost == "t.example.com")
        #expect(TableSort.compare(slow, first, by: .downloadLimit) == .orderedAscending)
        #expect(TableSort.compare(first, slow, by: .completedOn) == .orderedAscending)
        #expect(TableSort.compare(few, many, by: .seeds) == .orderedAscending)
        #expect(TableSort.compare(many, few, by: .ratio) == .orderedDescending)
    }

    @Test func theSummaryLineShowsUploads() {
        #expect(StatusBar.upload(QueueSummary()) == nil)
        var summary = QueueSummary()
        summary.seeding = 2
        summary.uploadBytesPerSecond = 1_000
        #expect(StatusBar.upload(summary) == "2 seeding — \(Format.speed(1_000))")
    }

    // MARK: Settings

    @Test func thePortIsCheckedAndRandomised() {
        let model = Fixture().model
        #expect(model.setTorrentPort("80") != nil && model.setTorrentPort("x") != nil && model.setTorrentPort("70000") != nil)
        #expect(model.settings.torrentPort == Settings().torrentPort)
        #expect(model.setTorrentPort(" 6881 ") == nil && model.settings.torrentPort == 6_881)
        model.randomiseTorrentPort()
        #expect(SettingsRange.randomPort.contains(model.settings.torrentPort))
        #expect(SettingsRange.uploadLimit("", .kilobytes) == 0 && SettingsRange.uploadLimit("2", .megabytes) == 2_000_000)
        #expect(SettingsRange.uploadLimit("x", .kilobytes) == nil)
    }

    @Test func theTorrentsTabUsesTheExactWords() throws {
        #expect(SettingsTab.shown.contains(.torrents) && SettingsTab.shown.contains(.search))
        #expect(TorrentSettingsView.encryptionNote == TorrentEncryption.helpText)
        let status = PortForwardingStatus(state: .forwarded, method: .natPMP)
        #expect(TorrentSettingsView.describe(status) == status.summary)
        for state in [PortForwardingStatus.State.off, .searching, .notForwarded] {
            #expect(TorrentSettingsView.describe(PortForwardingStatus(state: state)) == PortForwardingStatus(state: state).summary)
        }
    }

    /// Views are built and laid out, without a window.
    @Test func theTorrentViewsLayOut() {
        let fixture = Fixture()
        let job = torrent(.running, files: [TorrentFile(path: ["d", "a"], length: 5), TorrentFile(path: ["b"], length: 6)])
        fixture.show([job])
        let views: [AnyView] = [
            AnyView(TorrentSettingsView(model: fixture.model)), AnyView(TorrentFilesSheet(model: fixture.model, id: job.id)),
            AnyView(DetailsView(model: fixture.model, box: fixture.model.boxes[job.id]!)),
            AnyView(AddSheet(model: fixture.model, request: AddRequest(urls: [URL(string: "magnet:?xt=urn:btih:\(hash)")!]))),
            AnyView(JobTable(model: fixture.model).frame(width: 900, height: 300)),
        ]
        for view in views {
            let host = NSHostingView(rootView: view)
            host.layoutSubtreeIfNeeded()
            #expect(host.fittingSize.width > 100)
        }
    }
}
