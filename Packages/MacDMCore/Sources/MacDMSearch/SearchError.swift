import Foundation
import MacDMModels

/// Why a source could not be used. No case carries an address or any text from the server, so none
/// can carry an API key.
public enum SearchError: Error, Sendable, Equatable, CustomStringConvertible {
    /// Not a web address MacDM can use.
    case invalidAddress
    /// `http` to a host that is neither this Mac nor on a private network.
    case insecureAddress
    /// The secret store could not be read or written.
    case keyUnavailable
    /// The source did not accept the key, or wants one.
    case keyRejected
    /// The source's request or download allowance is used up.
    case limitReached
    /// A Torznab `<error>` reply, by its code.
    case server(code: Int)
    case httpStatus(Int)
    case timedOut
    case tooLarge
    case malformed
    /// The reply is not a search source's: a web page, for example.
    case notASource
    case searchUnavailable
    case redirectRefused
    /// A downloaded file that is not a torrent.
    case notATorrent
    case network(code: Int)

    public var description: String {
        switch self {
        case .invalidAddress: "the address is not a web address"
        case .insecureAddress: "http is allowed only for this Mac and private network addresses; use https"
        case .keyUnavailable: "the API key could not be read or saved"
        case .keyRejected: "the API key was not accepted"
        case .limitReached: "the request limit has been reached"
        case .server(let code): "the source reported error \(code)"
        case .httpStatus(let status): "the source answered with status \(status)"
        case .timedOut: "the source did not answer in time"
        case .tooLarge: "the reply is too large"
        case .malformed: "the reply could not be read"
        case .notASource: "the address is not a Torznab source"
        case .searchUnavailable: "the source does not offer search"
        case .redirectRefused: "the source redirected to another address, which MacDM does not follow"
        case .notATorrent: "the download is not a torrent file"
        case .network(let code): "the source could not be reached (\(code))"
        }
    }

    /// Torznab codes: 1xx are account and key problems, 5xx are allowances.
    static func server(replyCode code: Int) -> SearchError {
        switch code {
        case 100...199: .keyRejected
        case 500...599: .limitReached
        default: .server(code: code)
        }
    }
}

/// A source as results and errors name it.
public struct SourceRef: Sendable, Equatable, Hashable, Identifiable {
    public var id: UUID
    public var name: String

    public init(id: UUID, name: String) {
        self.id = id
        self.name = name
    }

    public init(_ source: SearchSource) {
        id = source.id
        let name = SearchText.line(source.displayName, limit: 80)
        self.name = name.isEmpty ? SearchText.line(source.baseURL.host() ?? "Source", limit: 80) : name
    }
}

public struct SourceFailure: Sendable, Equatable, Identifiable, CustomStringConvertible {
    public var source: SourceRef
    public var error: SearchError
    public var id: UUID { source.id }
    public var description: String { "\(source.name): \(error.description)" }

    public init(source: SourceRef, error: SearchError) {
        self.source = source
        self.error = error
    }
}
