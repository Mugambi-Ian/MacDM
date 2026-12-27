import Foundation
import MacDMModels
import MacDMStore
import MacDMTestSupport
import Network
import Synchronization
import Testing
@testable import MacDMTorrent

// The third part of the review of the torrent client (docs/review-torrent.md): bans that last, moves to another
// volume, and IPv4 addresses written as IPv6.

private let nowhere = [["http://127.0.0.1:9/a"]]
private let noPeers = AnnounceResponse(interval: 1_800, peers: [])
private let album = TorrentFixture.multiple("album", [
    .init(["one.bin"], size: 300_001, seed: 1), .init(["disc", "two.bin"], size: 200_003, seed: 2),
], pieceLength: 65_536, trackers: nowhere)
private let hash = InfoHash(v1: Digest20(album.infoHash)!)

private func exists(_ path: String) -> Bool { access(path, F_OK) == 0 }

/// Everything below `path` that is a file, with its bytes.
private func contents(_ path: String) -> [String: Data] {
    var result: [String: Data] = [:]
    for name in FileManager.default.enumerator(atPath: path)?.compactMap({ $0 as? String }) ?? [] {
        if let data = FileManager.default.contents(atPath: path + "/" + name) { result[name] = data }
    }
    return result
}

private extension PlayedStream {
    func greet(_ client: TestClient, _ job: Job) async {
        await client.client.session(job.id)?.adopt(self, PeerHandshake(capabilities: [], infoHash: Digest20(album.infoHash)!, peerID: PeerID([UInt8](remote.hostText.utf8.prefix(20)) + [UInt8](repeating: 45, count: max(0, 20 - remote.hostText.utf8.count)))!))
    }
}

/// Stops a move at one step as if the process had been killed there: whoever comes to it waits, and once
/// let go fails at every step.
private final class Death: Sendable {
    let step: TorrentMover.Step
    private let isDead = Atomic(false)
    private let gate = DispatchSemaphore(value: 0)
    let (reached, signal) = AsyncStream<Void>.makeStream()
    init(_ step: TorrentMover.Step) { self.step = step }

    var check: @Sendable (TorrentMover.Step) throws(StorageError) -> Void {
        { [self] (step) throws(StorageError) in
            if step == self.step, !isDead.exchange(true, ordering: .relaxed) {
                signal.yield()
                gate.wait()
            }
            if isDead.load(ordering: .relaxed) { throw StorageError(code: EIO, path: "") }
        }
    }
    func letGo() { gate.signal() }
}

@Suite(.serialized) struct ReviewLastTests {
    // MARK: Bans

    @Test func bansOfTheOwnerSurviveARestart() async throws {
        let folder = try TemporaryDirectory()
        func client() throws -> TestClient { try TestClient(folder: folder) { _ in } environment: { $0.tracker = FakeTracker { _, _ in noPeers } } }
        let first = try client()
        for address in ["9.9.9.9", "::ffff:8.8.8.8", "2001:db8::1"] { try await first.client.banPeer(address, port: 5) }
        await first.client.unban("2001:db8::1")
        // It is not shut down: a ban counts from when it was made.
        let second = try client()
        #expect(await Set(second.client.bannedPeers().map(\.address)) == ["9.9.9.9", "8.8.8.8"])
        let (job, _) = try await second.seed(album)
        for (host, isBanned) in [("9.9.9.9", true), ("::ffff:9.9.9.9", true), ("8.8.8.8", true), ("7.7.7.7", false)] {
            let stream = PlayedStream(host: host)
            await stream.greet(second, job)
            #expect(stream.isClosed == isBanned, "\(host)")
        }
        await second.client.unban("9.9.9.9")
        await second.client.shutDown()
        let third = try client()
        #expect(await third.client.bannedPeers().map(\.address) == ["8.8.8.8"])
        await first.client.shutDown()
        await third.client.shutDown()
    }

    @Test func onlyTheBansOfTheOwnerAreStored() async throws {
        let folder = try TemporaryDirectory()
        let file = folder.url.appending(path: "bans.json", directoryHint: .notDirectory)
        let notes = Mutex<[String]>([]), clock = Mutex(0.0)
        func list() -> BanList {
            BanList(file: file, now: { Date(timeIntervalSince1970: clock.withLock { $0 += 1; return $0 }) }) { note in notes.withLock { $0.append(note) } }
        }
        func key(_ number: Int) -> PeerAddress { PeerAddress(ip: [9, 1, UInt8(number / 256), UInt8(number % 256)], port: 0)! }
        let first = list()
        first.insert(key(1))
        first.insertForOwner(key(2))
        first.insert(key(2))
        first.insertForOwner(PeerAddress("127.0.0.1:77")!)
        #expect(first.all.map(\.kind) == [.owner, .owner, .badData] && first.all.map(\.address) == ["127.0.0.1:77", "9.1.0.2", "9.1.0.1"])
        await first.save()
        let second = list()
        #expect(second.all == first.all.filter { $0.kind == .owner } && notes.withLock { $0.isEmpty })

        // The oldest goes first, and somebody is told. Liars do not count.
        for number in 0..<BanList.ownerMaximum { second.insertForOwner(key(1_000 + number)) }
        #expect(second.all.count == BanList.ownerMaximum && !second.contains(key(2)) && !second.contains(PeerAddress("127.0.0.1:77")!) && second.contains(key(1_000)))
        #expect(notes.withLock { $0.count } == 2)
        await second.save()
        #expect(list().keys == second.keys)

        // From another version, or damaged.
        try Data(#"{"bans":[{"address":"9.9.9.9","bannedAt":5},{"address":"nonsense","bannedAt":5},{"address":7},{"address":"::ffff:8.8.8.8","bannedAt":6,"more":1}]}"#.utf8).write(to: file)
        #expect(list().all.map(\.address) == ["8.8.8.8", "9.9.9.9"])
        try Data("nonsense".utf8).write(to: file)
        #expect(list().all.isEmpty && notes.withLock { $0.count } == 3)
    }

    // MARK: Moving to another volume

    /// The owner changes a file after it was copied and before it is deleted.
    @Test(arguments: [TorrentMover.Step.verify(file: 0), .publish, .delete(file: 0)], [true, false])
    func aChangeDuringAMoveIsNotLost(_ step: TorrentMover.Step, isActive: Bool) async throws {
        let volume = try await TestVolume()
        let faults = Faults()
        let client = try TestClient { _ in } environment: { $0.tracker = FakeTracker { _, _ in noPeers }; $0.moveFault = faults.check }
        let (job, log) = try await client.seed(album)
        if !isActive { await client.client.pause(job.id) }
        let old = try #require(job.finalPath)
        let isDone = Atomic(false)
        faults.onStep {
            guard $0 == step, !isDone.exchange(true, ordering: .relaxed), let file = try? FileHandle(forUpdating: URL(filePath: old + "/one.bin")) else { return }
            try? file.write(contentsOf: Data("changed".utf8))
            try? file.close()
        }
        let new = try #require(try await client.client.moveFiles(job, to: volume.path, name: nil) { _ in }.path)
        #expect(contents(new)["one.bin"]?.prefix(7) == Data("changed".utf8))
        #expect(contents(new).count == 2 && !exists(old))
        // What is no longer the torrent is not offered to anybody.
        if isActive {
            await eventually { log.isOver }
            #expect(log.lastState?.seeding == .stopped(.damaged))
        } else {
            var job = job
            job.finalPath = new
            let log = EventLog(client.client.start(job, resume: true))
            await eventually { log.isOver }
            #expect(log.lastState?.seeding == .stopped(.damaged))
        }
        await client.client.shutDown()
        await volume.detach()
    }

    static let steps: [TorrentMover.Step] = [.open, .create, .copy(file: 0), .copy(file: 1), .sync(file: 1), .verify(file: 1), .publish, .record, .delete(file: 0), .unlink(file: 1)]

    /// Killed at any step of a move to another volume: there is one copy afterwards, and it is found.
    @Test(arguments: [true, false]) func aCrashDuringAMoveLeavesOneCopy(isActive: Bool) async throws {
        let volume = try await TestVolume()
        for step in Self.steps {
            let death = Death(step)
            let first = try TestClient { _ in } environment: { $0.tracker = FakeTracker { _, _ in noPeers }; $0.moveFault = death.check }
            let (job, _) = try await first.seed(album)
            if !isActive { await first.client.pause(job.id) }
            let old = try #require(job.finalPath), new = volume.path + "/album"
            // Something of the owner's keeps the old folder.
            try Data("note".utf8).write(to: URL(filePath: old + "/note.txt"))
            let move = Task { try? await first.client.moveFiles(job, to: volume.path, name: nil) { _ in } }
            for await _ in death.reached { break }

            let second = try TestClient(folder: first.folder) { _ in } environment: { $0.tracker = FakeTracker { _, _ in noPeers } }
            let log = EventLog(second.client.start(job, resume: true))
            await eventually { await second.client.torrentSnapshot(job.id)?.phase == .seeding }
            let copies = [old, new].filter { path in contents(path).count { $0.key.hasSuffix(".bin") } == 2 }
            #expect(copies.count == 1 && log.lastState?.path == copies.first, "\(step) \(copies)")
            #expect(copies.first.map { album.matches(URL(filePath: $0)) } == true, "\(step)")
            #expect(!contents(volume.path).keys.contains { $0.hasPrefix("album" + TorrentMover.temporarySuffix) }, "\(step)")
            #expect(contents(old)["note.txt"] != nil)
            await second.client.shutDown()
            death.letGo()
            _ = await move.value
            await first.client.shutDown()
            for name in try FileManager.default.contentsOfDirectory(atPath: volume.path) where name.hasPrefix("album") { try FileManager.default.removeItem(atPath: volume.path + "/" + name) }
        }
        await volume.detach()
    }

    /// Killed before anything is started again: the copy at the new place counts once it has its name. A file
    /// that the owner has changed since stays where it is.
    @Test func whatACrashLeavesIsSettledAtLaunch() async throws {
        let volume = try await TestVolume()
        for (step, isMoved, isChanged) in [(TorrentMover.Step.publish, false, false), (.record, true, false), (.unlink(file: 1), true, false), (.unlink(file: 0), true, true)] {
            let death = Death(step)
            let first = try TestClient { _ in } environment: { $0.tracker = FakeTracker { _, _ in noPeers }; $0.moveFault = death.check }
            let (job, _) = try await first.seed(album)
            await first.client.pause(job.id)
            let old = try #require(job.finalPath), new = volume.path + "/album"
            let move = Task { try? await first.client.moveFiles(job, to: volume.path, name: nil) { _ in } }
            for await _ in death.reached { break }
            if isChanged { try Data("mine".utf8).write(to: URL(filePath: old + "/one.bin")) }

            let second = try TestClient(folder: first.folder)
            #expect(await second.client.settleMoves([job]) == (isMoved ? [job.id: new] : [:]), "\(step)")
            #expect(album.matches(URL(filePath: isMoved ? new : old)), "\(step)")
            #expect(contents(isMoved ? old : volume.path + "/album.macdmmove") == (isChanged ? ["one.bin": Data("mine".utf8)] : [:]), "\(step)")
            #expect(TorrentFiles(paths: first.folder.paths).loadResume(hash)?.move == nil)
            // Once the job knows, there is nothing more to say.
            var told = job
            if isMoved { told.finalPath = new }
            #expect(await second.client.settleMoves([told]).isEmpty)
            await second.client.shutDown()
            death.letGo()
            _ = await move.value
            await first.client.shutDown()
            for name in try FileManager.default.contentsOfDirectory(atPath: volume.path) where name.hasPrefix("album") { try FileManager.default.removeItem(atPath: volume.path + "/" + name) }
        }
        await volume.detach()
    }

    /// Changed at both places: neither is lost.
    @Test func filesChangedAtBothPlacesStay() async throws {
        let volume = try await TestVolume()
        let faults = Faults()
        let client = try TestClient { _ in } environment: { $0.tracker = FakeTracker { _, _ in noPeers }; $0.moveFault = faults.check }
        let (job, _) = try await client.seed(album)
        await client.client.pause(job.id)
        let old = try #require(job.finalPath), new = volume.path + "/album"
        faults.onStep {
            guard $0 == .delete(file: 0) else { return }
            for (place, text) in [(old, "here"), (new, "there")] { try? Data(text.utf8).write(to: URL(filePath: place + "/one.bin")) }
        }
        #expect(try await client.client.moveFiles(job, to: volume.path, name: nil) { _ in }.path == new)
        #expect(contents(old) == ["one.bin": Data("here".utf8)] && contents(new)["one.bin"] == Data("there".utf8))
        await client.client.shutDown()
        await volume.detach()
    }

    /// Somebody else's folder took the name during the copy, and MacDM was killed after the copy was
    /// thrown away. That folder is not the copy, though its files have the same sizes.
    @Test(arguments: [true, false]) func aFolderOfSomebodyElseIsNotTakenForTheCopy(isActive: Bool) async throws {
        let volume = try await TestVolume()
        let new = volume.path + "/album", death = Death(.discarded)
        let first = try TestClient { _ in } environment: {
            $0.tracker = FakeTracker { _, _ in noPeers }
            $0.moveFault = { (step) throws(StorageError) in
                if step == .publish {
                    try? FileManager.default.createDirectory(atPath: new + "/disc", withIntermediateDirectories: true)
                    for (name, size) in [("one.bin", 300_001), ("disc/two.bin", 200_003)] { try? Data(count: size).write(to: URL(filePath: new + "/" + name)) }
                }
                try death.check(step)
            }
        }
        let (job, _) = try await first.seed(album)
        if !isActive { await first.client.pause(job.id) }
        let old = try #require(job.finalPath)
        let move = Task { try? await first.client.moveFiles(job, to: volume.path, name: nil) { _ in } }
        for await _ in death.reached { break }

        let second = try TestClient(folder: first.folder)
        #expect(await second.client.settleMoves([job]).isEmpty)
        #expect(album.matches(URL(filePath: old)) && contents(new).values.allSatisfy { $0.allSatisfy { $0 == 0 } })
        await second.client.shutDown()
        death.letGo()
        _ = await move.value
        await first.client.shutDown()
        await volume.detach()
    }

    /// The files are asked for while they are being moved: that is no crash.
    @Test func aMoveIsNotDisturbedByQuestions() async throws {
        let volume = try await TestVolume()
        let faults = Faults(), reached = AsyncStream<Void>.makeStream(), gate = DispatchSemaphore(value: 0)
        let client = try TestClient { _ in } environment: { $0.tracker = FakeTracker { _, _ in noPeers }; $0.moveFault = faults.check }
        let (job, _) = try await client.seed(album)
        await client.client.pause(job.id)
        faults.onStep {
            guard $0 == .publish else { return }
            reached.continuation.yield()
            gate.wait()
        }
        let move = Task { try await client.client.moveFiles(job, to: volume.path, name: nil) { _ in } }
        for await _ in reached.stream { break }
        #expect(await client.client.filesOnDisk(job).count == 1)
        #expect(await client.client.settleMoves([job]).isEmpty)
        gate.signal()
        #expect(try await move.value.path == volume.path + "/album" && album.matches(URL(filePath: volume.path + "/album")))
        await client.client.shutDown()
        await volume.detach()
    }

    /// Unfinished files called `.part` stayed behind.
    @Test func filesWithTheSuffixMoveToo() async throws {
        let volume = try await TestVolume()
        let big = TorrentFixture.multiple("big", [.init(["a.bin"], size: 6 * mebibyte, seed: 1), .init(["b.bin"], size: 1, seed: 2)], pieceLength: 65_536, trackers: nowhere)
        let seeder = try TestClient()
        try await seeder.seed(big)
        let port = try #require(seeder.client.portStatus.listening)
        let client = try TestClient { $0.torrentPartSuffix = true } environment: { $0.tracker = FakeTracker.peers { [port] } }
        let job = try await client.job(big) { $0.speedLimit = 1 << 20 }
        let log = EventLog(client.client.start(job, resume: false))
        await eventually { (log.progress.last?.received ?? 0) > mebibyte }
        await client.client.pause(job.id)
        let state = try await client.client.moveFiles(job, to: volume.path, name: nil) { _ in }
        #expect(try exists(#require(state.path) + "/a.bin.part"))
        #expect(!exists(client.downloads.path(percentEncoded: false) + "/big.macdmpart"))
        await client.client.shutDown()
        await seeder.client.shutDown()
        await volume.detach()
    }

    // MARK: IPv4 in IPv6

    @Test func mappedNetworksBlockTheirIPv4Addresses() throws {
        func ip(_ text: String) -> PeerAddress { PeerAddress(host: text, port: 1)! }
        let list = try IPBlocklist(Data("""
        ::ffff:1.2.3.0/120
        A name: with colons:::ffff:1.2.4.0/120
        ::ffff:0102:0500/120
        ::FFFF:1.2.6.7/128
        ::ffff:1.2.7.1-::ffff:1.2.7.9
        ::ffff:1.2.8.1
        1.2.9.0/120
        name:1.2.9.0/120
        ::ffff:1.2.9.0/129
        ::ffff:1.2.9.0/64
        """.utf8))
        #expect(list.rangeCount == 6 && list.ignoredLines == 4)
        for address in ["1.2.3.0", "1.2.3.255", "::ffff:1.2.3.4", "1.2.4.9", "1.2.5.255", "1.2.6.7", "1.2.7.5", "1.2.8.1"] { #expect(list.contains(ip(address)), "\(address)") }
        for address in ["1.2.2.255", "1.2.6.0", "1.2.6.8", "1.2.7.10", "1.2.9.1", "2001:db8::1"] { #expect(!list.contains(ip(address)), "\(address)") }
        let all = try IPBlocklist(Data("::ffff:0:0/96".utf8))
        #expect(all.contains(ip("0.0.0.0")) && all.contains(ip("255.255.255.255")) && !all.contains(ip("::1")))
    }

    /// Wherever an address comes from, a mapped one is the IPv4 address.
    @Test func aMappedAddressIsJudgedAsIPv4() throws {
        let mapped = [UInt8](repeating: 0, count: 10) + [255, 255, 10, 0, 0, 7]
        let four = PeerAddress(host: "10.0.0.7", port: 5)!
        #expect(PeerAddress(ip: mapped, port: 5) == four && PeerAddress(host: "::ffff:10.0.0.7", port: 5) == four && PeerAddress("[::ffff:a00:7]:5") == four)
        #expect(PeerAddress(.hostPort(host: .ipv6(IPv6Address(Data(mapped))!), port: 5)) == four)
        #expect(PeerAddress.compact(Data(mapped + [0, 5]), isIPv6: true, limit: 1) == [four] && PeerAddress(entered: "[::ffff:10.0.0.7]", port: 5) == four)

        let own = PeerAddress(host: "::ffff:127.0.0.1", port: 5)!
        #expect(own.isLoopback && !NetworkPolicy.live.allowsPeer(own) && !NetworkPolicy.live.allowsPeer(PeerAddress(host: "::ffff:224.0.0.1", port: 5)!))
        #expect(!NetworkPolicy.live.allowsWebSeed("[::ffff:127.0.0.1]"))
        let tests = NetworkPolicy.loopback { $0 == "127.0.0.1" }
        #expect(tests.allowsPeer(own) && !tests.allowsPeer(four))
        for host in ["127.0.0.1", "10.0.0.7", "192.168.1.1", "169.254.1.1"] {
            #expect(TrackerSchedule.isNearby("http://[::ffff:\(host)]:80/a"), "\(host)")
            #expect(URL(string: "http://[::ffff:\(host)]/")!.isNearer(than: URL(string: "http://9.9.9.9/")!))
        }
        #expect(!TrackerSchedule.isNearby("http://[::ffff:9.9.9.9]/a"))
    }

    /// A real connection from an IPv6 socket to our listener.
    @Test func aConnectionFromAMappedAddressIsBlocked() async throws {
        let client = try TestClient { _ in } environment: { $0.tracker = FakeTracker { _, _ in noPeers } }
        _ = try await client.seed(album)
        let port = try #require(client.client.portStatus.listening)
        /// The answer to a handshake. Empty: the connection was closed.
        func answer() async throws -> Data {
            let descriptor = socket(AF_INET6, SOCK_STREAM, 0)
            defer { close(descriptor) }
            var off: Int32 = 0
            setsockopt(descriptor, IPPROTO_IPV6, IPV6_V6ONLY, &off, socklen_t(MemoryLayout<Int32>.size))
            var target = sockaddr_in6()
            target.sin6_len = UInt8(MemoryLayout<sockaddr_in6>.size)
            target.sin6_family = sa_family_t(AF_INET6)
            target.sin6_port = port.bigEndian
            #expect(inet_pton(AF_INET6, "::ffff:127.0.0.1", &target.sin6_addr) == 1)
            let result = withUnsafePointer(to: &target) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { connect(descriptor, $0, socklen_t(MemoryLayout<sockaddr_in6>.size)) } }
            try #require(result == 0)
            _ = fcntl(descriptor, F_SETFL, O_NONBLOCK)
            var one: Int32 = 1
            setsockopt(descriptor, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout<Int32>.size))
            let greeting = PeerHandshake(capabilities: [], infoHash: Digest20(album.infoHash)!, peerID: PeerID([UInt8]("--------------------".utf8))!).encoded
            _ = greeting.withUnsafeBytes { send(descriptor, $0.baseAddress, $0.count, 0) }
            let received = Mutex(Data())
            await eventually {
                var buffer = [UInt8](repeating: 0, count: 1_024)
                let count = recv(descriptor, &buffer, buffer.count, 0)
                if count > 0 { received.withLock { $0.append(contentsOf: buffer[..<count]) } }
                return count == 0 || count < 0 && errno != EAGAIN || received.withLock { $0.count } >= 68
            }
            return received.withLock { $0 }
        }
        #expect(try await answer().count >= 68)
        let list = client.folder.url.appending(path: "list.txt")
        try Data("::ffff:127.0.0.0/104\n".utf8).write(to: list)
        try await client.client.importBlocklist(list)
        await client.changeSettings { $0.torrentBlocklistEnabled = true }
        #expect(try await answer().isEmpty)
        await client.client.shutDown()
    }
}
