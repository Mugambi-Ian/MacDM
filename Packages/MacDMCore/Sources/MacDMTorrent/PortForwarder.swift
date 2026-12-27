import Foundation
import Synchronization

/// Whether a router forwards the torrent port, for Settings (spec/13 section 16.7). That it does not
/// is no error: other people just may not be able to connect to this Mac.
public struct PortForwardingStatus: Sendable, Equatable {
    public enum State: String, Sendable, CaseIterable {
        /// Turned off, or nothing listens.
        case off
        case searching
        case forwarded
        case notForwarded
        /// The owner has not given MacDM access to the local network.
        case notAllowed
    }

    public enum Method: String, Sendable, CaseIterable {
        case pcp = "PCP"
        case natPMP = "NAT-PMP"
        case upnp = "UPnP"
    }

    public var state: State
    /// These three only when forwarded.
    public var method: Method?
    /// Can differ from `Settings.torrentPort`. Trackers and peers are told this one.
    public var externalPort: Int?
    public var externalAddress: String?
    /// Why it did not work, or why the last renewal did not.
    public var lastError: String?

    public init(state: State = .off, method: Method? = nil, externalPort: Int? = nil, externalAddress: String? = nil, lastError: String? = nil) {
        self.state = state
        self.method = method
        self.externalPort = externalPort
        self.externalAddress = externalAddress
        self.lastError = lastError
    }

    /// One line for Settings.
    public var summary: String {
        switch state {
        case .off: "Off"
        case .searching: "Asking your router…"
        case .forwarded: "Forwarded by your router (\(method?.rawValue ?? "?"))"
        case .notForwarded: "Not forwarded"
        case .notAllowed: "Not allowed"
        }
    }
}

/// What a router was asked to forward to this Mac.
struct PortMapping: Sendable, Equatable {
    enum Kind: Sendable, Equatable {
        /// The nonce proves to the router who may change the mapping.
        case pcp(nonce: Data)
        case natPMP
        case upnp(UPnPService)
    }

    var kind: Kind
    var router: Router
    var port: UInt16
    /// The router may choose different ones for the two protocols.
    var external: [MappedProtocol: UInt16]
    var externalAddress: Data?
    var lifetime = PortMapping.requestedLifetime

    static let requestedLifetime = Duration.seconds(7_200)

    var method: PortForwardingStatus.Method {
        switch kind {
        case .pcp: .pcp
        case .natPMP: .natPMP
        case .upnp: .upnp
        }
    }
}

/// The requests of spec/13 section 16, without the timing between them.
struct RouterClient: Sendable {
    static let requestedSeconds: UInt32 = 7_200
    /// For PCP and NAT-PMP together, before UPnP is tried.
    static let firstAnswerLimit = Duration.seconds(2)
    static let answerLimit = Duration.seconds(2)
    static let searchLimit = Duration.seconds(3)
    private static let maximumDevices = 8

    let network: ForwardingNetwork
    let time: TimeSource
    /// PCP: only who knows it may change what is there. Kept as long as this client, so that it still
    /// fits when the network was away for a while.
    private let nonce = Data((0..<12).map { _ in UInt8.random(in: .min ... .max) })

    init(network: ForwardingNetwork, time: TimeSource) {
        self.network = network
        self.time = time
    }

    /// `track` hears of each mapping before the router is asked for it, so that it can be removed even
    /// when the answer never arrives, and nil when the router refused it: the port may belong to
    /// another device. `previous` is asked for again, in the same way, first.
    func forward(_ port: UInt16, previous: PortMapping?, track: @Sendable (PortMapping?) async -> Void) async throws(ForwardingError) -> PortMapping {
        guard let router = network.router() else { throw ForwardingError("No router was found on this network.") }
        let previous = previous?.router == router && previous?.port == port ? previous : nil
        if let previous, let mapping = try await renew(previous, track) { return mapping }

        var refusal: ForwardingError?
        let start = time.now()
        switch try await pcp(router, port, previous, limit: .seconds(1), track) {
        case .mapped(let mapping): return mapping
        case .refused(let error): refusal = error
        case .noAnswer: break
        }
        switch try await natPMP(router, port, suggested: port, limit: max(.milliseconds(500), Self.firstAnswerLimit - (time.now() - start)), track) {
        case .mapped(let mapping): return mapping
        case .refused(let error): refusal = refusal ?? error
        case .noAnswer: break
        }
        guard !Task.isCancelled else { throw ForwardingError("Cancelled") }
        do { return try await upnp(router, port, track) } catch {
            // What the router said first is more telling than that it does not know UPnP.
            guard !error.isDenied, error == Self.noAnswer, let refusal else { throw error }
            throw refusal
        }
    }

    private static let noAnswer = ForwardingError("The router did not answer. It may not support this, or it is turned off there.")

    private enum Attempt { case mapped(PortMapping), refused(ForwardingError), noAnswer }

    /// nil: look for everything anew.
    private func renew(_ mapping: PortMapping, _ track: @Sendable (PortMapping?) async -> Void) async throws(ForwardingError) -> PortMapping? {
        let attempt: Attempt
        switch mapping.kind {
        case .pcp: attempt = try await pcp(mapping.router, mapping.port, mapping, limit: Self.answerLimit, track)
        case .natPMP: attempt = try await natPMP(mapping.router, mapping.port, suggested: mapping.external[.tcp] ?? mapping.port, limit: Self.answerLimit, track)
        case .upnp(let service):
            return try await add(service, mapping.router, mapping.port, external: mapping.external[.tcp] ?? mapping.port, track).mapping
        }
        if case .mapped(let renewed) = attempt { return renewed }
        return nil
    }

    // MARK: PCP

    private func pcp(_ router: Router, _ port: UInt16, _ previous: PortMapping?, limit: Duration, _ track: @Sendable (PortMapping?) async -> Void)
        async throws(ForwardingError) -> Attempt {
        var mapping = PortMapping(kind: .pcp(nonce: nonce), router: router, port: port, external: [:])
        if let previous, previous.kind == mapping.kind { mapping = previous }
        await track(mapping)

        func ask(_ kind: MappedProtocol, _ limit: Duration) async throws(ForwardingError) -> PCP.Answer? {
            let packet = PCP.request(kind, port: port, suggested: mapping.external[kind] ?? mapping.external[.tcp] ?? port,
                                     suggestedAddress: mapping.externalAddress, lifetime: Self.requestedSeconds, client: router.localAddress, nonce: nonce)
            return try await network.ask(router, packet, limit: limit, time) { PCP.answer($0, kind, port: port, nonce: nonce) }
        }
        switch try await ask(.tcp, limit) {
        case nil, .tooNew: return .noAnswer
        case .refused(let code): return .refused(ForwardingError("The router refused: \(PCP.reason(code))."))
        case .mapped(let tcp):
            guard tcp.externalPort != 0, tcp.lifetime != 0 else { return .refused(ForwardingError("The router refused.")) }
            mapping.external[.tcp] = tcp.externalPort
            mapping.externalAddress = tcp.externalAddress
            mapping.lifetime = Self.lifetime(tcp.lifetime)
            // Connections are what matters most: without UDP it is still worth having.
            if case .mapped(let udp) = try await ask(.udp, Self.answerLimit), udp.externalPort != 0 {
                mapping.external[.udp] = udp.externalPort
                mapping.lifetime = min(mapping.lifetime, Self.lifetime(udp.lifetime))
            }
            return .mapped(mapping)
        }
    }

    // MARK: NAT-PMP

    private func natPMP(_ router: Router, _ port: UInt16, suggested: UInt16, limit: Duration, _ track: @Sendable (PortMapping?) async -> Void)
        async throws(ForwardingError) -> Attempt {
        func refused(_ code: UInt16) -> Attempt { .refused(ForwardingError("The router refused: \(NATPMP.reason(code)).")) }
        var mapping = PortMapping(kind: .natPMP, router: router, port: port, external: [:])
        switch try await network.ask(router, NATPMP.addressRequest, limit: limit, time, read: NATPMP.addressAnswer) {
        case nil, .mapped: return .noAnswer
        case .refused(let code): return refused(code)
        case .address(let ip): mapping.externalAddress = ip == Data(count: 4) ? nil : ip
        }
        await track(mapping)
        for kind in MappedProtocol.allCases {
            let packet = NATPMP.request(kind, port: port, suggested: mapping.external[.tcp] ?? suggested, lifetime: Self.requestedSeconds)
            switch try await network.ask(router, packet, limit: Self.answerLimit, time, read: { NATPMP.mapAnswer($0, kind, port: port) }) {
            case .mapped(let external, let lifetime) where external != 0 && lifetime != 0:
                mapping.external[kind] = external
                mapping.lifetime = min(mapping.lifetime, Self.lifetime(lifetime))
            case .refused(let code) where kind == .tcp: return refused(code)
            default: if kind == .tcp { return .noAnswer }
            }
        }
        return .mapped(mapping)
    }

    /// Not longer than asked for, and long enough that a router cannot keep us busy.
    private static func lifetime(_ seconds: UInt32) -> Duration { .seconds(Int(min(max(seconds, 120), requestedSeconds))) }

    // MARK: UPnP

    private func upnp(_ router: Router, _ port: UInt16, _ track: @Sendable (PortMapping?) async -> Void) async throws(ForwardingError) -> PortMapping {
        guard let socket = SearchSocket(from: router.localAddress, in: network) else { throw Self.noAnswer }
        let failure = Atomic<Int32>(0)
        let timer = Task { [network, time] in
            // Sent twice, because packets get lost.
            for _ in 0..<2 {
                for type in SSDP.deviceTypes {
                    let error = socket.send(SSDP.search(type), to: network.searchAddress)
                    if error != 0 { failure.store(error, ordering: .relaxed) }
                }
                guard (try? await time.sleep(.seconds(1))) != nil else { break }
            }
            try? await time.sleep(Self.searchLimit - .seconds(2))
            socket.close()
        }
        defer {
            timer.cancel()
            socket.close()
        }
        var seen: [DeviceURL] = []
        var refusal: ForwardingError?
        for await (packet, sender) in socket.answers {
            guard !Task.isCancelled, network.isLocalDevice(sender, router), let location = SSDP.location(packet, from: sender),
                  !seen.contains(location), seen.count < Self.maximumDevices
            else { continue }
            seen.append(location)
            guard let description = try await network.request("GET", location, time), description.status == 200 else { continue }
            for service in UPnPService.find(in: description.body, from: location) {
                let result = try await add(service, router, port, external: port, track)
                if let mapping = result.mapping { return mapping }
                refusal = result.error ?? refusal
            }
        }
        // What the system says when the owner has not allowed the local network.
        if seen.isEmpty, failure.load(ordering: .relaxed) == EHOSTUNREACH { throw .denied }
        throw refusal ?? Self.noAnswer
    }

    private func add(_ service: UPnPService, _ router: Router, _ port: UInt16, external wanted: UInt16, _ track: @Sendable (PortMapping?) async -> Void)
        async throws(ForwardingError) -> (mapping: PortMapping?, error: ForwardingError?) {
        var mapping = PortMapping(kind: .upnp(service), router: router, port: port, external: [.tcp: wanted, .udp: wanted])
        var lease = Self.requestedSeconds
        var attempts = 0
        var code = 0

        func ask(_ kind: MappedProtocol, _ external: UInt16) async throws(ForwardingError) -> UPnPService.Outcome {
            try await service.call("AddPortMapping", [
                ("NewRemoteHost", ""), ("NewExternalPort", String(external)), ("NewProtocol", kind.name), ("NewInternalPort", String(port)),
                ("NewInternalClient", router.localAddress.map(String.init).joined(separator: ".")), ("NewEnabled", "1"),
                ("NewPortMappingDescription", "MacDM"), ("NewLeaseDuration", String(lease)),
            ], in: network, time)
        }
        ports: while attempts < 4, !Task.isCancelled {
            attempts += 1
            // Another device may have the port: then any other will do.
            let external = attempts == 1 ? wanted : .random(in: 10_000...60_000)
            mapping.external = [.tcp: external, .udp: external]
            await track(mapping)
            for kind in MappedProtocol.allCases {
                var outcome = try await ask(kind, external)
                // "Only permanent leases", and what routers say that do not know the reason themselves.
                if case .fault(let reason) = outcome, [725, 402, 501].contains(reason), lease != 0 {
                    lease = 0
                    outcome = try await ask(kind, external)
                }
                switch outcome {
                case .done: continue
                case .fault(718):
                    code = 718
                    await track(nil)
                    if kind == .udp { await delete(service, .tcp, external) }
                    continue ports
                case .fault(let reason):
                    if kind == .tcp {
                        await track(nil)
                        return (nil, ForwardingError("The router refused: \(UPnPService.reason(reason))."))
                    }
                    mapping.external[.udp] = nil
                case .noAnswer:
                    if kind == .tcp { return (nil, nil) }
                    // It may be there all the same, so it is removed later.
                }
            }
            if case .done(let values) = try await service.call("GetExternalIPAddress", in: network, time), let text = values["NewExternalIPAddress"],
               let ip = PeerAddress(host: text, port: 0), !ip.isIPv6, ip.ip != Data(count: 4) {
                mapping.externalAddress = ip.ip
            }
            return (mapping, nil)
        }
        return (nil, ForwardingError("The router refused: \(UPnPService.reason(code))."))
    }

    private func delete(_ service: UPnPService, _ kind: MappedProtocol, _ external: UInt16) async {
        _ = try? await service.call("DeletePortMapping", [("NewRemoteHost", ""), ("NewExternalPort", String(external)), ("NewProtocol", kind.name)], in: network, time)
    }

    // MARK: Removing

    /// As well as it goes; a router that does not hear it forgets the mapping when the time is over.
    func remove(_ mapping: PortMapping) async {
        await withTaskGroup(of: Void.self) { group in
            for kind in MappedProtocol.allCases {
                group.addTask {
                    switch mapping.kind {
                    case .pcp(let nonce):
                        let packet = PCP.request(kind, port: mapping.port, suggested: 0, suggestedAddress: nil, lifetime: 0, client: mapping.router.localAddress, nonce: nonce)
                        _ = try? await network.ask(mapping.router, packet, limit: Self.answerLimit, time) { PCP.answer($0, kind, port: mapping.port, nonce: nonce) }
                    case .natPMP:
                        let packet = NATPMP.request(kind, port: mapping.port, suggested: 0, lifetime: 0)
                        _ = try? await network.ask(mapping.router, packet, limit: Self.answerLimit, time) { NATPMP.mapAnswer($0, kind, port: mapping.port) }
                    case .upnp(let service):
                        guard let external = mapping.external[kind] else { return }
                        await delete(service, kind, external)
                    }
                }
            }
        }
    }
}

/// Keeps one port forwarded: asks, renews, and removes (spec/13 section 16).
actor PortForwarder {
    static let removalLimit = Duration.seconds(3)
    /// The first failure can be the permission prompt of the system still being open.
    static let retryAfter: [Duration] = [.seconds(60), .seconds(3_600)]

    private let client: RouterClient?
    private let time: TimeSource
    /// The external port, or nil. Called when it changes.
    private let onChange: @Sendable (UInt16?) -> Void
    private let shown = Mutex(PortForwardingStatus())

    private var wanted: UInt16?
    /// What the router has, or may have, been told.
    private var owned: PortMapping?
    /// What it confirmed, and until when it keeps that.
    private var confirmed: (mapping: PortMapping, until: Duration)?
    private var worker: Task<Void, Never>?
    private var isStopped = false
    private var announced: UInt16?

    /// Without a network it does nothing.
    init(network: ForwardingNetwork?, time: TimeSource, onChange: @escaping @Sendable (UInt16?) -> Void) {
        client = network.map { RouterClient(network: $0, time: time) }
        self.time = time
        self.onChange = onChange
    }

    nonisolated var status: PortForwardingStatus { shown.withLock { $0 } }

    /// The port that listens on this Mac, or nil for none. Returns at once.
    func forward(_ port: UInt16?) {
        guard client != nil, !isStopped, port != wanted else { return }
        wanted = port
        confirmed = nil
        publish(PortForwardingStatus(state: port == nil ? .off : .searching))
        restart()
    }

    /// Turned off without a word to the router, which nothing may be sent to any more. It forgets the
    /// mapping by itself, and nothing listens on the port.
    func abandon() {
        guard client != nil, !isStopped, wanted != nil || owned != nil else { return }
        wanted = nil
        confirmed = nil
        publish(PortForwardingStatus())
        worker?.cancel()
        worker = Task { [previous = worker] in
            await previous?.value
            self.owned = nil
        }
    }

    /// Another network, or the same after sleep: the router may be a different one or have forgotten.
    func networkChanged() {
        guard let client, !isStopped, wanted != nil else { return }
        if owned?.router != client.network.router() {
            confirmed = nil
            publish(PortForwardingStatus(state: .searching))
        }
        restart()
    }

    /// Removes the mapping; takes 3 seconds at most.
    func stop() async {
        guard client != nil else { return }
        if !isStopped {
            isStopped = true
            wanted = nil
            publish(PortForwardingStatus())
            restart()
        }
        await worker?.value
    }

    private func restart() {
        worker?.cancel()
        worker = Task { [previous = worker] in
            await previous?.value
            await self.work()
        }
    }

    private func publish(_ status: PortForwardingStatus) {
        shown.withLock { $0 = status }
        let port = status.externalPort.flatMap { UInt16(exactly: $0) }
        guard port != announced else { return }
        announced = port
        onChange(port)
    }

    private func work() async {
        guard let client, !Task.isCancelled else { return }
        if let old = owned, old.port != wanted {
            // On another network there is nobody to tell.
            if old.router == client.network.router() { await time.limit(Self.removalLimit) { await client.remove(old) } }
            guard !Task.isCancelled else { return }
            owned = nil
        }
        guard let port = wanted else { return }

        var failures = 0
        while !Task.isCancelled {
            let pause: Duration
            do {
                let mapping = try await client.forward(port, previous: owned) { await self.track($0) }
                owned = mapping
                guard !Task.isCancelled else { return }
                failures = 0
                confirmed = (mapping, time.now() + mapping.lifetime)
                publish(PortForwardingStatus(state: .forwarded, method: mapping.method, externalPort: Int(mapping.external[.tcp] ?? port),
                                             externalAddress: mapping.externalAddress.map { $0.map(String.init).joined(separator: ".") }))
                pause = mapping.lifetime / 2
            } catch {
                guard !Task.isCancelled else { return }
                if let confirmed, confirmed.until > time.now() {
                    // Still forwarded, only not renewed.
                    let left = confirmed.until - time.now()
                    owned = confirmed.mapping
                    var status = status
                    status.lastError = error.message
                    publish(status)
                    pause = min(left, max(.seconds(60), left / 2))
                } else {
                    confirmed = nil
                    // A router that did not answer these has nothing to forget. With UPnP it may have
                    // acted without an answer, and perhaps for good.
                    if case .upnp = owned?.kind {} else { owned = nil }
                    publish(PortForwardingStatus(state: error.isDenied ? .notAllowed : .notForwarded, lastError: error.message))
                    pause = Self.retryAfter[min(failures, Self.retryAfter.count - 1)]
                    failures += 1
                }
            }
            guard (try? await time.sleep(pause)) != nil else { return }
        }
    }

    private func track(_ mapping: PortMapping?) { owned = mapping }
}
