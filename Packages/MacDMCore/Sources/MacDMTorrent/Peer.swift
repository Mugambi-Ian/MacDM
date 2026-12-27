import Foundation
import MacDMModels

/// Who is at the other end, for strikes and bans that outlive a connection.
struct PeerIdentity: Sendable, Hashable {
    var address: PeerAddress
    var id: PeerID?
}

/// One connection. Only its session touches it, on the session's queue.
final class Peer {
    enum State { case connecting, handshaking, ready, closing }

    static let initialPipeline = 5
    static let maximumPipeline = 250
    static let maximumDropped = 1_000

    let id: SourceID
    let stream: any ByteStream
    let isIncoming: Bool
    /// Connected, or being connected, by hole punching.
    var isPunched = false
    var state: State
    /// When it reached its state, until it is ready.
    var since: Duration

    var peerID: PeerID?
    /// The hash this connection was made under: its swarm, and with it the version it speaks.
    var swarm: Digest20?
    var capabilities: PeerCapabilities = []
    /// nil unless both sides speak the fast extension.
    var fast: FastState?
    var handshake: ExtensionHandshake?
    /// Where others can connect to it: its address for outgoing connections, or what it told us.
    var listenAddress: PeerAddress?

    var parser = PeerMessageParser()
    var have: Bitfield?
    /// Received before the metadata was known.
    var earlyBitfield: Data?
    var earlyHaves: Set<Int> = []
    var mayStillSendBitfield = true

    var isChoking = true
    var isInterested = false
    var amChoking = true
    var amInterested = false

    // Downloading from it.
    var requests: [BlockRequest: Duration] = [:]
    /// Asked for once but given up: may still arrive.
    var dropped: Set<BlockRequest> = []
    var unsolicited = 0
    var lastBlock: Duration
    var isSnubbed = false
    var isThrottled = false
    var pipeline = Peer.initialPipeline
    var download = RateMeter()
    var downloaded: Int64 = 0

    // Uploading to it.
    var uploads: [BlockRequest] = []
    /// Being read from disk or handed to the network.
    var uploading = 0
    var isUploadDelayed = false
    var ignoredRequests = 0
    var upload = RateMeter()
    var uploaded: Int64 = 0

    var outbox = Data()
    var isFlushing = false
    /// Handed to the stream and not yet taken by it.
    var unsent = 0
    var lastReceived: Duration
    var lastSent: Duration

    init(id: SourceID, stream: any ByteStream, isIncoming: Bool, now: Duration) {
        self.id = id
        self.stream = stream
        self.isIncoming = isIncoming
        state = isIncoming ? .handshaking : .connecting
        since = now
        lastBlock = now
        lastReceived = now
        lastSent = now
        listenAddress = isIncoming ? nil : stream.remote
    }

    var isReady: Bool { state == .ready }
    var isSeed: Bool { have?.isComplete ?? false }
    /// It wants nothing from anybody (BEP 21): it has all, or all it was told to get.
    var isUploadOnly = false
    /// Two of these have nothing to say to each other.
    var wantsNothing: Bool { isSeed || isUploadOnly }
    var identity: PeerIdentity { PeerIdentity(address: (listenAddress ?? stream.remote).banKey, id: peerID) }

    func drop(_ block: BlockRequest) {
        requests[block] = nil
        if dropped.count >= Self.maximumDropped { dropped.removeAll() }
        dropped.insert(block)
    }

    func row(optimistic: SourceID?, origin: PeerOrigin?) -> TorrentProgress.PeerRow {
        var flags: Set<TorrentProgress.PeerRow.Flag> = []
        if isIncoming { flags.insert(.incoming) }
        if isInterested { flags.insert(.interested) }
        if isChoking { flags.insert(.choking) }
        if !amChoking { flags.insert(.unchoked) }
        if optimistic == id { flags.insert(.optimistic) }
        if isSnubbed { flags.insert(.snubbed) }
        if isSeed { flags.insert(.seed) }
        return TorrentProgress.PeerRow(
            address: stream.remote.description, transport: stream.transport,
            client: handshake?.client.flatMap { $0.isEmpty ? nil : $0 } ?? peerID?.clientName ?? "Unknown",
            progress: have.map { $0.count > 0 ? Double($0.setCount) / Double($0.count) : 0 } ?? 0,
            downloadBytesPerSecond: download.bytesPerSecond, uploadBytesPerSecond: upload.bytesPerSecond,
            downloadedBytes: downloaded, uploadedBytes: uploaded, flags: flags, isEncrypted: stream.isEncrypted,
            source: origin?.source ?? (isIncoming ? .incoming : nil))
    }
}

/// An address this torrent could connect to.
struct KnownPeer: Sendable {
    static let backOff: [Duration] = [1, 5, 30].map { .seconds($0 * 60) }
    static let maximum = 2_000
    /// Strangers may not fill the list: the rest is for trackers, the owner, and those who connect to us.
    static let maximumFromStrangers = 1_500

    var origin: PeerOrigin
    var failures = 0
    var nextAttempt = Duration.zero
    var connection: SourceID?
    /// Has everything, or wants no more: of no use once we are complete.
    var isSeed = false
    var hasConnected = false
    /// What peer exchange said about it. Unconfirmed.
    var hints: PeerExchangeFlags = []
    /// Under which hash it was found or reached. nil: not known.
    var swarm: Digest20?
    /// Refused the first hash of a hybrid torrent.
    var triesOtherSwarm = false
    /// Connected peers that told us of it, for hole punching. The latest last.
    var sharedBy: [SourceID] = []
    static let maximumSharers = 8

    mutating func failed(_ now: Duration) {
        connection = nil
        nextAttempt = now + Self.backOff[min(failures, Self.backOff.count - 1)]
        failures += 1
    }

    mutating func ended(_ now: Duration) {
        connection = nil
        failures = 0
        nextAttempt = now + Self.backOff[0]
    }
}
