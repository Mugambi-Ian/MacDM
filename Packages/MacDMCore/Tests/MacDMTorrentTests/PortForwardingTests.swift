import Foundation
import MacDMModels
import MacDMTestSupport
import Synchronization
import Testing
@testable import MacDMTorrent

/// A port on this Mac at which nobody listens.
private let nobody: UInt16 = 9

/// A forwarder on a clock that only the test moves.
private final class Bench: Sendable {
    let clock = ManualClock()
    let forwarder: PortForwarder
    private let seen: Changes

    private final class Changes: Sendable { let all = Mutex<[UInt16?]>([]) }

    init(gateway: UInt16 = nobody, search: UInt16 = nobody, _ configure: (inout ForwardingNetwork) -> Void = { _ in }) {
        var network = ForwardingNetwork.loopback(mappingPort: gateway, searchPort: search)
        configure(&network)
        let seen = Changes()
        self.seen = seen
        forwarder = PortForwarder(network: network, time: .make(clock)) { port in seen.all.withLock { $0.append(port) } }
    }

    /// What the rest of the client was told.
    var changes: [UInt16?] { seen.all.withLock { $0 } }
    var status: PortForwardingStatus { forwarder.status }

    /// Until the outcome is known and the forwarder sleeps until the next renewal or attempt.
    func settle(_ state: PortForwardingStatus.State, sourceLocation: SourceLocation = #_sourceLocation) async {
        await eventually(sourceLocation: sourceLocation) { self.status.state == state && self.clock.sleeperCount == 1 }
    }

    /// Past the time for PCP and NAT-PMP. The clock stands still from the first search on, so that no
    /// time limit decides.
    func search(_ router: ScriptedUPnPRouter) async { _ = await advance { !router.searches.isEmpty } }

    /// Moves the clock only while nothing but one pause is waited for, so that a slow Mac cannot
    /// turn an answer on its way into silence.
    func idle(by step: Duration, until condition: () -> Bool) async {
        await eventually(within: .seconds(60)) {
            guard clock.sleeperCount == 1 else { return false }
            if condition() { return true }
            await clock.advance(by: step)
            return false
        }
    }

    /// Moves the clock until `condition` holds, and returns how far.
    func advance(by step: Duration = .milliseconds(100), until condition: () -> Bool) async -> Duration {
        let start = clock.now.offset
        await eventually {
            if condition() { return true }
            await clock.advance(by: step)
            return false
        }
        return clock.now.offset - start
    }
}

private func hex(_ text: String) -> Data {
    let digits = Array(text.filter { !$0.isWhitespace })
    return Data(stride(from: 0, to: digits.count, by: 2).map { UInt8(String(digits[$0...($0 + 1)]), radix: 16)! })
}

// MARK: - NAT-PMP and PCP

@Suite struct GatewayTests {
    @Test func T35_packetsAsInTheStandards() {
        let nonce = hex("000102030405060708090a0b")
        let client = Data([192, 168, 1, 20])
        // RFC 6887 sections 7.1 and 11.1.
        #expect(PCP.request(.tcp, port: 51_413, suggested: 51_413, suggestedAddress: nil, lifetime: 7_200, client: client, nonce: nonce) == hex("""
            02 01 0000 00001c20 00000000000000000000ffff c0a80114
            000102030405060708090a0b 06 000000 c8d5 c8d5 00000000000000000000ffff 00000000
            """))
        let answer = hex("""
            02 81 00 00 00000e10 00000001 000000000000000000000000
            000102030405060708090a0b 11 000000 c8d5 9c41 00000000000000000000ffff cb007109
            """)
        #expect(PCP.answer(answer, .udp, port: 51_413, nonce: nonce)
            == .mapped(.init(externalPort: 40_001, externalAddress: Data([203, 0, 113, 9]), lifetime: 3_600)))
        // Meant for another request.
        #expect(PCP.answer(answer, .tcp, port: 51_413, nonce: nonce) == nil)
        #expect(PCP.answer(answer, .udp, port: 51_414, nonce: nonce) == nil)
        #expect(PCP.answer(answer, .udp, port: 51_413, nonce: Data(count: 12)) == nil)
        #expect(PCP.answer(Data(answer.dropLast()), .udp, port: 51_413, nonce: nonce) == nil)
        #expect(PCP.answer(hex("0081 0001 00000001"), .tcp, port: 1, nonce: nonce) == .tooNew)

        // RFC 6886 sections 3.2 and 3.3.
        #expect(NATPMP.request(.udp, port: 51_413, suggested: 51_413, lifetime: 7_200) == hex("00 01 0000 c8d5 c8d5 00001c20"))
        #expect(NATPMP.request(.tcp, port: 51_413, suggested: 0, lifetime: 0) == hex("00 02 0000 c8d5 0000 00000000"))
        #expect(NATPMP.addressAnswer(hex("00 80 0000 00000001 cb007109")) == .address(Data([203, 0, 113, 9])))
        #expect(NATPMP.addressAnswer(hex("00 80 0003 00000001 00000000")) == .refused(code: 3))
        #expect(NATPMP.mapAnswer(hex("00 82 0000 00000001 c8d5 9c41 00000e10"), .tcp, port: 51_413) == .mapped(externalPort: 40_001, lifetime: 3_600))
        #expect(NATPMP.mapAnswer(hex("00 81 0000 00000001 c8d5 9c41 00000e10"), .tcp, port: 51_413) == nil)
    }

    @Test(arguments: [PortForwardingStatus.Method.pcp, .natPMP])
    func T35_mapsRenewsAtHalfLifeAndRemoves(method: PortForwardingStatus.Method) async throws {
        let gateway = try ScriptedGateway {
            $0.speaksPCP = method == .pcp
            // The router has given our port to somebody else.
            $0.externalPort = 40_001
            // Answers to other requests, which must not count.
            $0.noise = [Data([0]), Data([0, 129]), Data(count: 60), Data(repeating: 0xFF, count: 60)]
        }
        let bench = Bench(gateway: gateway.port)
        await bench.forwarder.forward(51_413)
        await bench.settle(.forwarded)
        #expect(bench.status == PortForwardingStatus(state: .forwarded, method: method, externalPort: 40_001, externalAddress: "198.51.100.7"))
        #expect(bench.status.summary == "Forwarded by your router (\(method.rawValue))")
        #expect(bench.changes == [40_001])
        #expect(gateway.mappings == ["tcp 51413": 40_001, "udp 51413": 40_001])
        let kind: ScriptedGateway.Request.Kind = method == .pcp ? .pcp : .natPMP
        let first = gateway.requests.filter { $0.kind == kind }
        try #require(first.count == 2)
        #expect(first.map(\.transport) == ["tcp", "udp"] && first.allSatisfy { $0.lifetime == 7_200 && $0.port == 51_413 } && first[0].suggested == 51_413)
        if method == .pcp { #expect(first[0].client == Data(count: 10) + Data([0xFF, 0xFF, 127, 0, 0, 1]) && first[0].nonce != Data(count: 12)) }
        // The older protocol is not asked when the newer one works.
        #expect(gateway.requests.contains { $0.kind == .natPMPAddress } == (method == .natPMP))

        let before = gateway.requests.count
        await bench.clock.advance(by: .seconds(3_599))
        #expect(gateway.requests.count == before)
        await bench.clock.advance(by: .seconds(1))
        await eventually { gateway.requests.filter { $0.kind == kind }.count >= 4 }
        await bench.settle(.forwarded)
        let second = gateway.requests.filter { $0.kind == kind }.suffix(2)
        #expect(second.map(\.transport) == ["tcp", "udp"] && second.allSatisfy { $0.lifetime == 7_200 && $0.suggested == 40_001 && $0.nonce == first[0].nonce })
        #expect(bench.changes == [40_001])

        await bench.forwarder.stop()
        #expect(gateway.mappings.isEmpty && bench.status.state == .off && bench.changes == [40_001, nil])
        let last = gateway.requests.suffix(2)
        #expect(last.allSatisfy { $0.lifetime == 0 && $0.suggested == 0 && $0.nonce == first[0].nonce } && Set(last.map(\.transport)) == ["tcp", "udp"])
        // Over for good.
        await bench.forwarder.forward(51_413)
        await bench.forwarder.networkChanged()
        #expect(bench.status.state == .off && bench.clock.sleeperCount == 0)
    }

    @Test func T35_shorterLifetimeAndANewPortAtRenewal() async throws {
        let gateway = try ScriptedGateway { $0.lifetime = 600 }
        let bench = Bench(gateway: gateway.port)
        await bench.forwarder.forward(6_000)
        await bench.settle(.forwarded)
        #expect(bench.status.externalPort == 6_000)
        gateway.forgetEverything()
        gateway.change { $0.externalPort = 6_001 }
        await bench.clock.advance(by: .seconds(299))
        #expect(gateway.requests.isEmpty)
        await bench.clock.advance(by: .seconds(1))
        await eventually { bench.changes == [6_000, 6_001] }
        await bench.settle(.forwarded)
        // A lifetime of a second does not keep us busy.
        gateway.change { $0.lifetime = 1 }
        await bench.clock.advance(by: .seconds(300))
        await eventually { gateway.requests.count == 4 }
        await bench.settle(.forwarded)
        await bench.clock.advance(by: .seconds(59))
        #expect(gateway.requests.count == 4)
        await bench.forwarder.stop()
    }

    @Test func T35_lostPacketsAreSentAgain() async throws {
        let gateway = try ScriptedGateway { $0.ignored = 2 }
        let bench = Bench(gateway: gateway.port)
        await bench.forwarder.forward(6_000)
        await eventually { gateway.requests.count == 1 }
        await bench.clock.advance(by: .milliseconds(249))
        #expect(gateway.requests.count == 1)
        await bench.clock.advance(by: .milliseconds(1))
        await eventually { gateway.requests.count == 2 }
        await bench.clock.advance(by: .milliseconds(499))
        #expect(gateway.requests.count == 2)
        await bench.clock.advance(by: .milliseconds(1))
        await bench.settle(.forwarded)
        #expect(bench.status.method == .pcp)
        await bench.forwarder.stop()
    }

    @Test func T35_renewalFailsAndTheMappingRunsOut() async throws {
        let gateway = try ScriptedGateway()
        // Hears the searches and does not answer.
        let mute = try await ScriptedUPnPRouter.start { $0.deviceVersion = nil }
        let bench = Bench(gateway: gateway.port, search: mute.searchPort)
        await bench.forwarder.forward(6_000)
        await bench.settle(.forwarded)
        gateway.change { $0.refusal = 8 }
        await bench.clock.advance(by: .seconds(3_600))
        await eventually { !mute.searches.isEmpty }
        // What was granted still stands.
        await bench.idle(by: .milliseconds(500)) { bench.status.lastError == "The router refused: no resources left." }
        await bench.settle(.forwarded)
        #expect(bench.status.externalPort == 6_000 && bench.changes == [6_000])
        await bench.idle(by: .seconds(60)) { bench.status.state == .notForwarded }
        #expect(bench.clock.now.offset >= .seconds(7_200) && bench.changes == [6_000, nil])
        // It is asked again after a minute, without anybody's help.
        gateway.change { $0.refusal = 0 }
        await bench.clock.advance(by: .seconds(60))
        await bench.settle(.forwarded)
        #expect(bench.changes == [6_000, nil, 6_000])
        await bench.forwarder.stop()
        #expect(gateway.mappings.isEmpty)
    }

    @Test func T35_portChangeSettingOffAndNetworkChange() async throws {
        let gateway = try ScriptedGateway()
        let place = Mutex(ForwardingNetwork.loopback(mappingPort: 0, searchPort: nobody).router())
        let bench = Bench(gateway: gateway.port) { $0.router = { place.withLock { $0 } } }
        await bench.forwarder.forward(6_000)
        await bench.settle(.forwarded)
        await bench.forwarder.forward(6_000)
        #expect(gateway.requests.count == 2)
        let nonce = gateway.requests[0].nonce

        await bench.forwarder.forward(6_001)
        #expect(bench.status.state == .searching && bench.changes == [6_000, nil])
        await bench.settle(.forwarded)
        #expect(gateway.mappings == ["tcp 6001": 6_001, "udp 6001": 6_001])
        #expect(gateway.requests.filter { $0.port == 6_000 && $0.lifetime == 0 }.count == 2)

        // After sleep the same router has forgotten everything.
        gateway.forgetEverything()
        await bench.forwarder.networkChanged()
        await eventually { gateway.mappings.count == 2 }
        await bench.settle(.forwarded)
        #expect(bench.changes == [6_000, nil, 6_001])

        // No network, and then another one, whose router never knew the old mapping.
        place.withLock { $0 = nil }
        await bench.forwarder.networkChanged()
        await bench.settle(.notForwarded)
        #expect(bench.status.lastError == "No router was found on this network." && bench.changes.last == .some(nil))
        gateway.forgetEverything()
        place.withLock { $0 = Router(address: Data([127, 0, 0, 1]), localAddress: Data([127, 0, 0, 1]), netmask: Data([255, 255, 0, 0])) }
        await bench.forwarder.networkChanged()
        await bench.settle(.forwarded)
        // The same nonce as before: a router that does remember would refuse another.
        #expect(gateway.requests.allSatisfy { $0.lifetime != 0 && $0.nonce == nonce })

        await bench.forwarder.forward(nil)
        #expect(bench.status == PortForwardingStatus() && bench.changes.last == .some(nil))
        await eventually { gateway.mappings.isEmpty }
        await bench.forwarder.stop()
    }

    @Test func T35_quittingIsNotHeldUpByADeadRouter() async throws {
        let gateway = try ScriptedGateway()
        let bench = Bench(gateway: gateway.port)
        await bench.forwarder.forward(6_000)
        await bench.settle(.forwarded)
        gateway.change { $0.isSilent = true }
        let isOver = Atomic(false)
        let start = bench.clock.now.offset
        let stop = Task {
            await bench.forwarder.stop()
            isOver.store(true, ordering: .relaxed)
        }
        await eventually { gateway.requests.filter { $0.lifetime == 0 }.count >= 2 }
        let taken = await bench.advance { isOver.load(ordering: .relaxed) }
        await stop.value
        #expect(taken <= .seconds(3) && bench.clock.now.offset - start <= .seconds(3))

        // And at once when no router ever answered.
        let mute = try ScriptedGateway { $0.isSilent = true }
        let lonely = Bench(gateway: mute.port)
        await lonely.forwarder.forward(6_000)
        _ = await lonely.advance { lonely.status.state == .notForwarded }
        await lonely.settle(.notForwarded)
        let asked = mute.requests.count
        await lonely.forwarder.stop()
        #expect(mute.requests.count == asked)
    }

    @Test func T35_refusalIsReported() async throws {
        for (pcp, message) in [(true, "The router refused: not authorised."), (false, "The router refused: not authorised.")] {
            let gateway = try ScriptedGateway {
                $0.speaksPCP = pcp
                $0.refusal = 2
            }
            let mute = try await ScriptedUPnPRouter.start { $0.deviceVersion = nil }
            let bench = Bench(gateway: gateway.port, search: mute.searchPort)
            await bench.forwarder.forward(6_000)
            await eventually { !mute.searches.isEmpty }
            _ = await bench.advance { bench.status.state == .notForwarded }
            #expect(bench.status.lastError == message && bench.status.summary == "Not forwarded" && bench.changes.isEmpty)
            await bench.forwarder.stop()
        }
    }
}

// MARK: - UPnP

@Suite struct UPnPTests {
    private static let addOrder = ["NewRemoteHost", "NewExternalPort", "NewProtocol", "NewInternalPort", "NewInternalClient", "NewEnabled",
                                   "NewPortMappingDescription", "NewLeaseDuration"]

    @Test(arguments: [1, 2], [false, true]) func T36_addsAndDeletesWithTheRightArguments(version: Int, usesChunks: Bool) async throws {
        let router = try await ScriptedUPnPRouter.start {
            $0.deviceVersion = version
            $0.service = version == 1 ? "urn:schemas-upnp-org:service:WANPPPConnection:1" : "urn:schemas-upnp-org:service:WANIPConnection:2"
            $0.usesChunks = usesChunks
        }
        let gateway = try ScriptedGateway { $0.isSilent = true }
        let bench = Bench(gateway: gateway.port, search: router.searchPort)
        await bench.forwarder.forward(51_413)
        // Two seconds belong to PCP and NAT-PMP.
        await eventually { gateway.requests.contains { $0.kind == .pcp } }
        let waited = await bench.advance { !router.searches.isEmpty }
        #expect(waited >= .milliseconds(1_900) && waited <= .milliseconds(2_300))
        #expect(gateway.requests.contains { $0.kind == .natPMPAddress })
        await bench.settle(.forwarded)
        #expect(bench.status == PortForwardingStatus(state: .forwarded, method: .upnp, externalPort: 51_413, externalAddress: "203.0.113.9"))
        #expect(router.gets == ["/desc.xml"])

        let service = version == 1 ? "urn:schemas-upnp-org:service:WANPPPConnection:1" : "urn:schemas-upnp-org:service:WANIPConnection:2"
        let adds = router.calls.filter { $0.action == "AddPortMapping" }
        #expect(adds.map { $0.arguments["NewProtocol"] } == ["TCP", "UDP"])
        for call in adds {
            #expect(call.path == "/ctl/IPConn" && call.soapAction == "\"\(service)#AddPortMapping\"" && call.order == Self.addOrder)
            #expect(call.arguments.filter { $0.key != "NewProtocol" } == [
                "NewRemoteHost": "", "NewExternalPort": "51413", "NewInternalPort": "51413", "NewInternalClient": "127.0.0.1", "NewEnabled": "1",
                "NewPortMappingDescription": "MacDM", "NewLeaseDuration": "7200",
            ])
        }

        // Renewed without another search.
        let searches = router.searches.count
        await bench.clock.advance(by: .seconds(3_600))
        await eventually { router.calls.filter { $0.action == "AddPortMapping" }.count == 4 }
        await bench.settle(.forwarded)
        #expect(router.searches.count == searches && router.gets.count == 1)

        await bench.forwarder.stop()
        let deletes = router.calls.filter { $0.action == "DeletePortMapping" }
        #expect(Set(deletes.map { $0.arguments["NewProtocol"] }) == ["TCP", "UDP"] && deletes.count == 2)
        #expect(deletes.allSatisfy { $0.order == ["NewRemoteHost", "NewExternalPort", "NewProtocol"] && $0.arguments["NewExternalPort"] == "51413" })
        #expect(router.mappings.isEmpty)
    }

    @Test func T36_routersThatRejectLeasesAndPortsInUse() async throws {
        for code in [725, 402] {
            let router = try await ScriptedUPnPRouter.start { $0.fault = { $0.arguments["NewLeaseDuration"].map { $0 != "0" } == true ? code : nil } }
            let bench = Bench(search: router.searchPort)
            await bench.forwarder.forward(6_000)
            await bench.search(router)
            await bench.settle(.forwarded)
            #expect(router.mappings.values.allSatisfy { $0["NewLeaseDuration"] == "0" } && router.mappings.count == 2)
            await bench.forwarder.stop()
            #expect(router.mappings.isEmpty)
        }

        // Taken for UDP only: both protocols move to the same other port.
        let router = try await ScriptedUPnPRouter.start {
            $0.fault = { $0.action == "AddPortMapping" && $0.arguments["NewExternalPort"] == "6000" && $0.arguments["NewProtocol"] == "UDP" ? 718 : nil }
        }
        let bench = Bench(search: router.searchPort)
        await bench.forwarder.forward(6_000)
        await bench.search(router)
        await bench.settle(.forwarded)
        let port = try #require(bench.status.externalPort)
        #expect(port != 6_000 && Set(router.mappings.keys) == ["TCP \(port)", "UDP \(port)"])
        #expect(router.mappings.values.allSatisfy { $0["NewInternalPort"] == "6000" } && bench.changes == [UInt16(port)])
        await bench.forwarder.stop()
        #expect(router.mappings.isEmpty)

        // Refused for good: nothing of ours is there, so nothing is deleted.
        let strict = try await ScriptedUPnPRouter.start { $0.fault = { _ in 718 } }
        let loser = Bench(search: strict.searchPort)
        await loser.forwarder.forward(6_000)
        await loser.search(strict)
        await eventually { strict.calls.count == 4 }
        _ = await loser.advance { loser.status.state == .notForwarded }
        #expect(loser.status.lastError == "The router refused: the port is in use by another device.")
        await loser.forwarder.stop()
        #expect(!strict.calls.contains { $0.action == "DeletePortMapping" })
    }

    @Test func T36_descriptionsFromElsewhereAreRefused() async throws {
        let other = try await ScriptedUPnPRouter.start { _ in }
        // Every one of these leads away from the machine that answered, or is not plain HTTP.
        let locations = ["http://192.0.2.1/desc.xml", "http://127.0.0.2:\(other.httpPort)/desc.xml", "http://localhost:\(other.httpPort)/desc.xml",
                         "https://127.0.0.1:\(other.httpPort)/desc.xml", "http://user@127.0.0.1:\(other.httpPort)/desc.xml",
                         "http://127.0.0.1@192.0.2.1/desc.xml", "http://2130706433:\(other.httpPort)/desc.xml", "http://127.1:\(other.httpPort)/desc.xml",
                         "file:///etc/hosts", "http://[::1]:\(other.httpPort)/desc.xml", "http://127.0.0.1:0/", "/desc.xml", ""]
        for location in locations {
            let router = try await ScriptedUPnPRouter.start { $0.location = location }
            let bench = Bench(search: router.searchPort)
            await bench.forwarder.forward(6_000)
            await bench.search(router)
            _ = await bench.advance { bench.status.state == .notForwarded }
            #expect(router.gets.isEmpty && other.gets.isEmpty, "\(location)")
            await bench.forwarder.stop()
        }

        // The device itself is not on the router's network.
        let router = try await ScriptedUPnPRouter.start { _ in }
        let bench = Bench(search: router.searchPort) { network in
            network.isLocalDevice = { ip, _ in Router(address: Data([192, 168, 1, 1]), localAddress: Data([192, 168, 1, 20]), netmask: Data([255, 255, 255, 0])).isLocalDevice(ip) }
        }
        await bench.forwarder.forward(6_000)
        await bench.search(router)
        _ = await bench.advance { bench.status.state == .notForwarded }
        #expect(router.gets.isEmpty)
        await bench.forwarder.stop()
    }

    @Test func T36_descriptionsThatAreNotFollowed() async throws {
        let other = try await ScriptedUPnPRouter.start { _ in }
        let elsewhere = "http://127.0.0.2:\(other.httpPort)"
        func description(_ body: String, prologue: String = "") -> Data { Data("<?xml version=\"1.0\"?>\(prologue)<root>\(body)</root>".utf8) }
        func service(_ url: String) -> String {
            "<device><serviceList><service><serviceType>urn:schemas-upnp-org:service:WANIPConnection:1</serviceType><controlURL>\(url)</controlURL></service></serviceList></device>"
        }
        let cases: [(String, @Sendable (inout ScriptedUPnPRouter.Behaviour) -> Void)] = [
            ("control on another machine", { [d = description(service("\(elsewhere)/ctl"))] in $0.description = d }),
            ("base on another machine", { [d = description("<URLBase>\(elsewhere)/</URLBase>" + service("/ctl"))] in $0.description = d }),
            ("protocol-relative", { [d = description(service("//192.0.2.1/ctl"))] in $0.description = d }),
            ("redirect", {
                $0.descriptionStatus = "302 Found"
                $0.descriptionHeaders = "Location: http://127.0.0.1:\(other.httpPort)/desc.xml\r\n"
            }),
            ("more than 256 KiB", { [d = description(String(repeating: " ", count: 256 * 1024) + service("/ctl"))] in $0.description = d }),
            ("external entity", { [d = description(service("&x;"), prologue: "<!DOCTYPE root [<!ENTITY x SYSTEM \"file:///etc/hosts\">]>")] in $0.description = d }),
            ("entity bomb", { [d = description(service("/ctl"), prologue: "<!DOCTYPE r [<!ENTITY a \"aaaa\"><!ENTITY b \"&a;&a;\">]>")] in $0.description = d }),
            ("not XML", { $0.description = Data("<root><device>".utf8) }),
            ("very deep", { [d = description(String(repeating: "<a>", count: 5_000))] in $0.description = d }),
            ("another service", { $0.service = "urn:schemas-upnp-org:service:WANIPConnection:9" }),
        ]
        for (name, configure) in cases {
            let router = try await ScriptedUPnPRouter.start(configure)
            let bench = Bench(search: router.searchPort)
            await bench.forwarder.forward(6_000)
            await bench.search(router)
            await eventually { router.gets.count == 1 }
            try await Task.sleep(for: .milliseconds(100))
            _ = await bench.advance { bench.status.state == .notForwarded }
            #expect(router.calls.isEmpty && other.calls.isEmpty && other.gets.isEmpty, "\(name)")
            await bench.forwarder.stop()
        }
    }

    @Test func T36_descriptionAddressesAreResolved() throws {
        let device = Data([192, 168, 1, 1])
        let location = try #require(DeviceURL("http://192.168.1.1:5000/a/desc.xml?x=1", on: device))
        #expect(location.host == "192.168.1.1:5000" && location.path == "/a/desc.xml?x=1")
        #expect(location.resolve("/ctl", base: nil) == DeviceURL("http://192.168.1.1:5000/ctl", on: device))
        #expect(location.resolve("ctl", base: nil) == DeviceURL("http://192.168.1.1:5000/a/ctl", on: device))
        #expect(location.resolve("ctl", base: "http://192.168.1.1:80/b/") == DeviceURL("http://192.168.1.1/b/ctl", on: device))
        #expect(location.resolve("http://192.168.1.1:81/ctl", base: "http://10.0.0.1/") == DeviceURL("http://192.168.1.1:81/ctl", on: device))
        #expect(location.resolve("ctl", base: "http://10.0.0.1/") == nil && location.resolve("http://10.0.0.1/", base: nil) == nil)
        #expect(DeviceURL("http://192.168.1.1/a b\r\nX: y", on: device) == nil || DeviceURL("http://192.168.1.1/a b\r\nX: y", on: device)?.path.contains("\r") == false)
    }

    @Test func httpRepliesInEveryForm() {
        func parse(_ text: String, atEnd: Bool = false) -> HTTPReply.Parsed { HTTPReply.parse(Data(text.utf8), isAtEnd: atEnd) }
        let ok = HTTPReply.Parsed.complete(HTTPReply(status: 200, body: Data("hello".utf8)))
        #expect(parse("HTTP/1.1 200 OK\r\ncontent-LENGTH: 5\r\n\r\nhello!") == ok)
        #expect(parse("HTTP/1.1 200 OK\r\nContent-Length: 5\r\n\r\nhell") == .incomplete)
        #expect(parse("HTTP/1.0 200\r\n\r\nhello") == .incomplete && parse("HTTP/1.0 200\r\n\r\nhello", atEnd: true) == ok)
        #expect(parse("HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\n\r\n2\r\nhe\r\n3;a=b\r\nllo\r\n0\r\n\r\n") == ok)
        #expect(parse("HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\n\r\n2\r\nhe\r\n3\r\nll") == .incomplete)
        #expect(parse("HTTP/1.1 100 Continue\r\n\r\nHTTP/1.1 200 OK\r\nContent-Length: 5\r\n\r\nhello") == ok)
        for bad in ["HTTP/1.1 200 OK\r\nContent-Length: -1\r\n\r\n", "HTTP/1.1 200 OK\r\nContent-Length: 99999999999999999999\r\n\r\n", "ICY 200 OK\r\n\r\n",
                    "HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\n\r\nzz\r\n", "HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\n\r\n-5\r\n",
                    "HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\n\r\n7fffffffffffffff\r\n", String(repeating: "x", count: 20_000)] {
            #expect(parse(bad) == .invalid, "\(bad.prefix(80))")
        }
    }

    @Test func whatRoutersSaySurvivesFuzzing() async throws {
        var random = SeededGenerator(state: 36)
        let description = Data("<root><URLBase>http://192.168.1.1/</URLBase><s:service xmlns:s=\"x\"><serviceType>\(UPnPService.types[0])</serviceType><controlURL>/c</controlURL></s:service></root>".utf8)
        let device = Data([192, 168, 1, 1])
        let location = try #require(DeviceURL("http://192.168.1.1/d", on: device))
        #expect(UPnPService.find(in: description, from: location).map(\.control.path) == ["/c"])
        let samples = [
            Data("HTTP/1.1 200 OK\r\nST: \(SSDP.deviceTypes[0])\r\nLOCATION: http://192.168.1.1/d\r\n\r\n".utf8), description,
            Data("HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\n\r\n2\r\nhe\r\n3\r\nllo\r\n0\r\n\r\n".utf8),
            hex("0281000000000e1000000001000000000000000000000000000102030405060708090a0b11000000c8d59c4100000000000000000000ffffcb007109"),
            hex("00820000 00000001 c8d59c41 00000e10"),
        ]
        for _ in 0..<4_000 {
            var bytes = [UInt8](samples.randomElement(using: &random)!)
            for _ in 0...Int.random(in: 0..<5, using: &random) { bytes[Int.random(in: 0..<bytes.count, using: &random)] = .random(in: .min ... .max, using: &random) }
            let data = Data(bytes.prefix(.random(in: 0...bytes.count, using: &random)))
            if let found = SSDP.location(data, from: device) { #expect(found.address == device) }
            for service in UPnPService.find(in: data, from: location) { #expect(service.control.address == device) }
            _ = HTTPReply.parse(data, isAtEnd: true)
            _ = PCP.answer(data, .udp, port: 51_413, nonce: hex("000102030405060708090a0b"))
            _ = NATPMP.addressAnswer(data)
            _ = NATPMP.mapAnswer(data, .tcp, port: 51_413)
            _ = RoutingTable.routes(data)
            _ = UPnPService.outcome(HTTPReply(status: 500, body: data), "AddPortMapping")
        }
    }
}

// MARK: - Finding the router

@Suite struct RoutingTableTests {
    /// One message of a dump. Addresses as they are in memory; the mask of the default route is
    /// empty, and others are cut after their last byte.
    private func message(flags: Int32, interface: UInt16, _ addresses: [[UInt8]]) -> [UInt8] {
        let body = addresses.flatMap { $0 + [UInt8](repeating: 0, count: $0.isEmpty ? 4 : (4 - $0.count % 4) % 4) }
        var header = rt_msghdr()
        header.rtm_msglen = UInt16(MemoryLayout<rt_msghdr>.size + body.count)
        header.rtm_version = UInt8(RTM_VERSION)
        header.rtm_type = UInt8(RTM_GET)
        header.rtm_index = interface
        header.rtm_flags = flags
        header.rtm_addrs = (1 << Int32(addresses.count)) - 1
        return withUnsafeBytes(of: header) { Array($0) } + body
    }

    private func ipv4(_ a: UInt8, _ b: UInt8, _ c: UInt8, _ d: UInt8) -> [UInt8] { [16, UInt8(AF_INET), 0, 0, a, b, c, d] + [UInt8](repeating: 0, count: 8) }

    @Test func theDefaultRouteIsFound() throws {
        let link: [UInt8] = [20, UInt8(AF_LINK), 5, 0] + [UInt8](repeating: 7, count: 16)
        let up = RTF_UP | RTF_GATEWAY
        let dump = message(flags: up | RTF_IFSCOPE, interface: 9, [ipv4(0, 0, 0, 0), ipv4(10, 9, 9, 1), []])
            + message(flags: RTF_UP, interface: 12, [ipv4(0, 0, 0, 0), link, []])
            + message(flags: up, interface: 4, [ipv4(0, 0, 0, 0), ipv4(192, 168, 1, 1), []])
            + message(flags: up, interface: 4, [ipv4(10, 0, 0, 0), ipv4(192, 168, 1, 7), [5, 0, 0, 0, 255]])
            + message(flags: up | RTF_HOST, interface: 4, [ipv4(0, 0, 0, 0), ipv4(192, 168, 1, 8)])
        let routes = RoutingTable.routes(dump)
        #expect(routes.count == 5)
        let route = try #require(routes.filter(\.isDefault).first)
        #expect(routes.filter(\.isDefault).count == 1 && route.gateway == Data([192, 168, 1, 1]) && route.interface == 4)
        #expect(routes[3].mask == Data([255, 0, 0, 0]) && routes[1].gateway == nil && routes[4].mask == nil)
        // Cut anywhere: no crash, and nothing invented.
        for count in 0..<dump.count { #expect(RoutingTable.routes(dump.prefix(count)).count < 5) }
    }

    /// Reads the real table, which sends nothing, but looks only at the part about this Mac itself.
    @Test func theSystemsTableCanBeRead() throws {
        let loopback = if_nametoindex("lo0")
        let own = RoutingTable.read().filter { $0.interface == loopback && $0.destination.first == 127 }
        #expect(own.contains { $0.destination == Data([127, 0, 0, 1]) || $0.mask == Data([255, 0, 0, 0]) })
        #expect(RoutingTable.addresses(ofInterface: loopback).contains { $0.address == Data([127, 0, 0, 1]) && $0.mask == Data([255, 0, 0, 0]) })
    }

    @Test func onlyThePrivateSubnetIsLocal() {
        let router = Router(address: Data([192, 168, 1, 1]), localAddress: Data([192, 168, 1, 20]), netmask: Data([255, 255, 255, 0]))
        #expect(router.isLocalDevice(router.address) && router.isLocalDevice(Data([192, 168, 1, 254])))
        for other: [UInt8] in [[192, 168, 2, 1], [10, 0, 0, 1], [8, 8, 8, 8], [127, 0, 0, 1], [192, 168, 1, 20], [], [192, 168, 1]] {
            #expect(!router.isLocalDevice(Data(other)), "\(other)")
        }
        // A public subnet, and a mask that takes in everything.
        #expect(!Router(address: Data(), localAddress: Data([203, 0, 113, 5]), netmask: Data([255, 255, 255, 0])).isLocalDevice(Data([203, 0, 113, 1])))
        #expect(!Router(address: Data(), localAddress: Data([10, 0, 0, 5]), netmask: Data(count: 4)).isLocalDevice(Data([10, 9, 9, 9])))
        for ip: [UInt8] in [[172, 15, 0, 1], [172, 32, 0, 1], [100, 64, 0, 1], [169, 253, 0, 1], [192, 169, 0, 1]] { #expect(!Router.isPrivate(Data(ip))) }
        for ip: [UInt8] in [[172, 16, 0, 1], [172, 31, 0, 1], [10, 0, 0, 1], [169, 254, 0, 1]] { #expect(Router.isPrivate(Data(ip))) }
        #expect(ForwardingNetwork.live.searchAddress.description == "239.255.255.250:1900" && ForwardingNetwork.live.mappingPort == 5351)
        #expect(!ForwardingNetwork.loopback(mappingPort: 1, searchPort: 1).maySend(to: Data([239, 255, 255, 250])))
    }
}

// MARK: - In the client

@Suite(.serialized) struct ForwardingClientTests {
    @Test func T35_trackersHearTheExternalPort() async throws {
        let gateway = try ScriptedGateway { $0.externalPort = 40_123 }
        let clock = ManualClock()
        let tracker = FakeTracker(clock: clock) { _, _ in AnnounceResponse(interval: 1_800, peers: []) }
        let client = try TestClient(clock: clock) { _ in } environment: {
            $0.tracker = tracker
            $0.forwarding = .loopback(mappingPort: gateway.port, searchPort: nobody)
        }
        let fixture = TorrentFixture.single("map.bin", size: 100_000, trackers: [["http://127.0.0.1:9/a"]])
        _ = try await client.seed(fixture)
        await eventually { client.client.portForwardingStatus.state == .forwarded }
        let listening = try #require(client.client.portStatus.listening)
        #expect(client.client.portStatus.mapped == 40_123 && client.client.portStatus.announced == 40_123)
        #expect(gateway.mappings == ["tcp \(listening)": 40_123, "udp \(listening)": 40_123])
        // If the first announce was quicker than the router, another one follows as soon as the
        // tracker allows, which is after a minute and not after half an hour.
        await eventually { !tracker.all.isEmpty }
        await eventually {
            if tracker.all.last?.request.port == 40_123 { return true }
            await clock.advance(by: .milliseconds(500))
            return false
        }
        #expect(tracker.all.count <= 2 && clock.now.offset < .seconds(70))

        await client.changeSettings { $0.torrentPortForwarding = false }
        await eventually { gateway.mappings.isEmpty }
        #expect(client.client.portStatus.mapped == nil && client.client.portStatus.announced == listening && client.client.portForwardingStatus.state == .off)

        await client.changeSettings { $0.torrentPortForwarding = true }
        await eventually { gateway.mappings.count == 2 }
        await client.client.networkDidChange()
        await eventually { client.client.portForwardingStatus.state == .forwarded }
        // Without a listener there is nothing to forward.
        await client.changeSettings { $0.torrentListenEnabled = false }
        await eventually { gateway.mappings.isEmpty }
        await client.changeSettings { $0.torrentListenEnabled = true }
        await eventually { gateway.mappings.count == 2 }
        await client.client.shutDown()
        #expect(gateway.mappings.isEmpty)
    }

    @Test func aClientForThisMacOnlyHasNoRouter() async throws {
        let client = try TestClient { $0.torrentPortForwarding = true } environment: { $0.tracker = FakeTracker.peers { [] } }
        _ = try await client.seed(.single("none.bin", size: 1_000, trackers: [["http://127.0.0.1:9/a"]]))
        await client.client.networkDidChange()
        #expect(client.client.portForwardingStatus == PortForwardingStatus() && client.client.portStatus.mapped == nil)
        await client.client.shutDown()
    }

    @Test func thePortChangeWaitsForTheAnnounceOnItsWay() {
        var schedule = TrackerSchedule([["http://127.0.0.1/a"]])
        let first = schedule.due(.zero)
        #expect(first.count == 1)
        schedule.portChanged(.seconds(1))
        #expect(schedule.due(.seconds(1)).isEmpty)
        schedule.succeeded(first[0], AnnounceResponse(interval: 1_800, minimumInterval: 120, peers: []), now: .seconds(2))
        #expect(schedule.due(.seconds(121)).isEmpty)
        let second = schedule.due(.seconds(122))
        #expect(second.map(\.event) == [.none])
        schedule.succeeded(second[0], AnnounceResponse(interval: 1_800, peers: []), now: .seconds(122))
        #expect(schedule.due(.seconds(1_000)).isEmpty)
        schedule.portChanged(.seconds(1_000))
        #expect(schedule.due(.seconds(1_000)).count == 1)
    }
}
