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
