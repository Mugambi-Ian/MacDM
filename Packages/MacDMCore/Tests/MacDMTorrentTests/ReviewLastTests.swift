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
