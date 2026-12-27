import Foundation
import MacDMTestSupport
import Testing
@testable import MacDMTorrent

// Numbers that other clients must agree on, against the examples printed in the standards.

private func address(_ text: String, _ port: UInt16 = 6_881) -> PeerAddress { PeerAddress(host: text, port: port)! }

struct StandardsTests {
    @Test func checksumOfTheStandardInput() {
        // The check value of CRC-32C in every catalogue.
        #expect(CRC32C.checksum(Array("123456789".utf8)) == 0xE306_9283)
        #expect(CRC32C.checksum([UInt8]()) == 0)
    }

    /// The table in BEP 42: address, last byte, and the first bytes of the id. 21 bits are fixed.
    @Test(arguments: [("124.31.75.21", UInt8(1), [UInt8]([0x5F, 0xBF, 0xBF])), ("21.75.31.124", 86, [0x5A, 0x3C, 0xE9]),
                      ("65.23.51.170", 22, [0xA5, 0xD4, 0x32]), ("84.124.73.14", 65, [0x1B, 0x03, 0x21]), ("43.213.53.83", 90, [0xE5, 0x6F, 0x6C])])
    func T53_nodeIDsFitTheirAddress(host: String, random: UInt8, start: [UInt8]) throws {
        for _ in 0..<20 {
            let id = NodeID.secure(for: address(host), random: random)
            let bytes = [UInt8](id.bytes)
            #expect(bytes[0] == start[0] && bytes[1] == start[1] && bytes[2] & 0xF8 == start[2] & 0xF8 && bytes[19] == random)
            #expect(id.isValid(for: address(host)) && !id.isValid(for: address("8.8.4.4")))
        }
        // The printed id itself is accepted, and refused with one of the fixed bits changed.
        let printed = start + [UInt8](repeating: 0x77, count: 16) + [random]
        #expect(NodeID(printed)?.isValid(for: address(host)) == true)
        for bit in 0..<21 {
            var wrong = printed
            wrong[bit / 8] ^= 0x80 >> UInt8(bit % 8)
            #expect(NodeID(wrong)?.isValid(for: address(host)) == false)
        }
    }

    @Test func T53_ipv6AndLocalAddresses() {
        for _ in 0..<50 {
            let v6 = address("2001:db8:85a3::8a2e:370:7334")
            #expect(NodeID.secure(for: v6).isValid(for: v6))
        }
        // Only the first 8 bytes of an IPv6 address count.
        #expect(NodeID.secure(for: address("2001:db8:1:2::1")).isValid(for: address("2001:db8:1:2:ffff::9")))
        for local in ["10.1.2.3", "172.16.0.1", "192.168.0.9", "169.254.1.1", "127.0.0.1", "fe80::1", "fd00::1", "::1"] {
            #expect(NodeID.random().isValid(for: address(local)))
        }
    }

    @Test func majorityOfTenVotesDecides() {
        var vote = AddressVote()
        let (own, lie) = (address("203.0.113.5"), address("203.0.113.66"))
        func voter(_ index: Int) -> PeerAddress { address("198.51.100.\(index)") }
        for index in 0..<5 { #expect({ vote.add(lie, from: voter(index)) }() == nil) }
        for index in 5..<9 { #expect({ vote.add(own, from: voter(index)) }() == nil) }
        // Five against five is no majority.
        #expect({ vote.add(own, from: voter(9)) }() == nil)
        // One host, however often it speaks, has one vote. Its port does not matter.
        for port in 1..<20 { #expect({ vote.add(lie, from: address("198.51.100.1", UInt16(port))) }() == nil) }
        let result = { vote.add(own, from: voter(10)) }()
        #expect(result?.hostText == "203.0.113.5")
        // Not addresses of a local network, of another family, or that cannot belong to a host.
        for (claim, from) in [("192.168.1.5", "198.51.100.77"), ("::1", "2001:db8::1"), ("2001:db8::5", "198.51.100.77"), ("224.0.0.1", "198.51.100.77")] {
            for _ in 0..<20 { #expect({ vote.add(address(claim), from: address(from)) }() == nil) }
        }
    }

    /// The two examples in BEP 40, and the rules around them.
    @Test func canonicalPriority() {
        let client = address("123.213.32.10")
        #expect(PeerPriority.of(client, address("98.76.54.32")) == 0xEC2D_7224)
        #expect(PeerPriority.of(client, address("123.213.32.234")) == 0x9956_8189)
        #expect(PeerPriority.of(address("98.76.54.32"), client) == 0xEC2D_7224)
        // Same address: the ports, low one first.
        #expect(PeerPriority.of(address("1.2.3.4", 0x04D2), address("1.2.3.4", 0x012C)) == CRC32C.checksum([0x01, 0x2C, 0x04, 0xD2]))
        // Same /16: the third byte counts fully, the last by half.
        #expect(PeerPriority.of(address("230.12.23.1"), address("230.12.123.3")) == CRC32C.checksum([230, 12, 23, 1, 230, 12, 123, 1]))
        #expect(PeerPriority.of(client, address("::1")) == nil)
        // Every other bit of what follows the first 6 bytes of IPv6 is left out.
        #expect(PeerPriority.of(address("2001:db8:1::1"), address("2001:db8:2::1")) == PeerPriority.of(address("2001:db8:1::3"), address("2001:db8:2:aaaa::1")))
        #expect(PeerPriority.of(address("2001:db8:1::1"), address("2001:db8:1:ff00::1")) != PeerPriority.of(address("2001:db8:1::1"), address("2001:db8:1:5500::1")))

        let external = ExternalAddresses()
        #expect(external.priority(of: address("98.76.54.32"), port: 1) == nil)
        external[.ipv4] = client
        #expect(external.priority(of: address("98.76.54.32"), port: 1) == 0xEC2D_7224 && external.priority(of: address("192.168.1.1"), port: 1) == nil)
    }

    /// The example in BEP 6: 80.4.4.200, 1313 pieces, an info-hash of 0xAA.
    @Test func T48_allowedFastSetOfTheStandard() throws {
        let hash = try #require(Digest20(Data(repeating: 0xAA, count: 20)))
        let peer = address("80.4.4.200")
        #expect(AllowedFast.pieces(for: peer, infoHash: hash, pieceCount: 1_313, count: 7) == [1_059, 431, 808, 1_217, 287, 376, 1_188])
        #expect(AllowedFast.pieces(for: peer, infoHash: hash, pieceCount: 1_313, count: 9) == [1_059, 431, 808, 1_217, 287, 376, 1_188, 353, 508])
        // The whole /24 gets the same.
        #expect(AllowedFast.pieces(for: address("80.4.4.1", 9), infoHash: hash, pieceCount: 1_313, count: 7) == [1_059, 431, 808, 1_217, 287, 376, 1_188])
        #expect(AllowedFast.pieces(for: peer, infoHash: hash, pieceCount: 4) == [0, 1, 2, 3])
        #expect(AllowedFast.pieces(for: peer, infoHash: hash, pieceCount: 11).sorted().count == 10)
        #expect(AllowedFast.pieces(for: address("::1"), infoHash: hash, pieceCount: 1_313).isEmpty)
    }
}
