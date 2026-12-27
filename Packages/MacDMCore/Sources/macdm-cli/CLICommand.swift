import Foundation
import MacDMModels

struct UsageError: Error, CustomStringConvertible {
    var description: String
    init(_ description: String) { self.description = description }
}

struct GetOptions {
    var url: URL
    var outputDirectory = FileManager.default.currentDirectoryPath
    var connections = ConnectionPolicy.default
    var mirrors: [URL] = []
    /// Bytes per second.
    var limit: Int64?
    var jsonProgress = false
}

enum CLICommand {
    case get(GetOptions)
    case resume(sidecar: String)
    case importPreview(stateFile: String)
    case metaDump(metaFile: String)
    case createTorrent(CreateOptions)
    case help

    static let usage = """
        usage:
          macdm-cli get <url> [--out dir] [--connections adaptive|N] [--mirror url]... [--limit bytes] [--json-progress]
          macdm-cli resume <sidecar>
          macdm-cli import-preview <state.json>
          macdm-cli meta-dump <file.meta>
          macdm-cli torrent create <file or folder> [--out file.torrent] [--version 1|2|hybrid] [--piece-length bytes]
                    [--tracker url[,url]...]... [--web-seed url]... [--private] [--comment text] [--source tag]
                    [--include-hidden] [--magnet]
        """

    var name: String {
        switch self {
        case .get: "get"
        case .resume: "resume"
        case .importPreview: "import-preview"
        case .metaDump: "meta-dump"
        case .createTorrent: "torrent create"
        case .help: "help"
        }
    }

    var workPackage: String {
        switch self {
        case .get, .resume, .help: "WP1"
        case .importPreview, .metaDump: "WP3"
        case .createTorrent: "WP34"
        }
    }

    init(_ arguments: [String]) throws {
        guard let name = arguments.first else { throw UsageError("missing command") }
        let rest = Array(arguments.dropFirst())
        switch name {
        case "get": self = .get(try Self.parseGet(rest))
        case "resume": self = .resume(sidecar: try Self.onlyArgument(rest, "a sidecar path"))
        case "import-preview": self = .importPreview(stateFile: try Self.onlyArgument(rest, "a state.json path"))
        case "meta-dump": self = .metaDump(metaFile: try Self.onlyArgument(rest, "a .meta path"))
        case "torrent": self = .createTorrent(try CreateOptions(rest))
        case "help", "-h", "--help": self = .help
        default: throw UsageError("unknown command \"\(name)\"")
        }
    }

    private static func onlyArgument(_ arguments: [String], _ what: String) throws -> String {
        guard arguments.count == 1, !arguments[0].hasPrefix("--") else { throw UsageError("expected \(what)") }
        return arguments[0]
    }

    private static func parseGet(_ arguments: [String]) throws -> GetOptions {
        var options: GetOptions?
        var changes: [(inout GetOptions) -> Void] = []
        var remaining = arguments[...]

        func value(for flag: String) throws -> String {
            guard let value = remaining.popFirst() else { throw UsageError("\(flag) needs a value") }
            return value
        }
        func webURL(_ text: String) throws -> URL {
            guard let url = URL(string: text), url.isWebURL else { throw UsageError("not an http or https URL") }
            return url
        }

        while let argument = remaining.popFirst() {
            switch argument {
            case "--out":
                let directory = try value(for: argument)
                changes.append { $0.outputDirectory = directory }
            case "--connections":
                let text = try value(for: argument)
                let policy: ConnectionPolicy
                if text == "adaptive" {
                    policy = .default
                } else if let count = Int(text), (1...ConnectionPolicy.maximumConnections).contains(count) {
                    policy = .fixed(count)
                } else {
                    throw UsageError("--connections takes \"adaptive\" or 1 to \(ConnectionPolicy.maximumConnections)")
                }
                changes.append { $0.connections = policy }
            case "--mirror":
                let mirror = try webURL(value(for: argument))
                changes.append { $0.mirrors.append(mirror) }
            case "--limit":
                guard let limit = Int64(try value(for: argument)), limit > 0 else {
                    throw UsageError("--limit takes a number of bytes per second above 0")
                }
                changes.append { $0.limit = limit }
            case "--json-progress":
                changes.append { $0.jsonProgress = true }
            default:
                guard !argument.hasPrefix("--") else { throw UsageError("unknown option \(argument)") }
                guard options == nil else { throw UsageError("only one URL is allowed") }
                options = GetOptions(url: try webURL(argument))
            }
        }
        guard var result = options else { throw UsageError("get needs a URL") }
        for change in changes { change(&result) }
        return result
    }
}
