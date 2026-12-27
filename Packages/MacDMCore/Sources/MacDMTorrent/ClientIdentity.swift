/// How this client names itself to others: in the peer id, the extension handshake, and the DHT.
enum ClientIdentity {
    static let major = 1
    static let minor = 0

    static var name: String { "MacDM \(major).\(minor)" }
    /// The start of the peer id: one digit each for major, minor, and two parts we do not use.
    static var peerIDPrefix: String { "-MD\(major)\(minor)00-" }
    /// The `v` field of DHT queries.
    static var nodeVersion: [UInt8] { Array("MD".utf8) + [UInt8(major), UInt8(minor)] }
}
