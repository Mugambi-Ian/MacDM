import Dispatch
import Foundation
import MacDMModels
import MacDMTorrent

struct CreateOptions {
    var recipe: TorrentRecipe
    var output: String?
    var printsMagnet = false

    /// What follows `torrent`.
    init(_ arguments: [String]) throws {
        guard arguments.first == "create" else { throw UsageError("the only torrent command is \"create\"") }
        var remaining = arguments.dropFirst()
        var source: String?
        var recipe = TorrentRecipe(source: URL(filePath: "/"))
        func value(_ flag: String) throws -> String {
            guard let value = remaining.popFirst() else { throw UsageError("\(flag) needs a value") }
            return value
        }
        while let argument = remaining.popFirst() {
            switch argument {
            case "--out": output = try value(argument)
            case "--version":
                switch try value(argument) {
                case "1": recipe.version = .v1
                case "2": recipe.version = .v2
                case "hybrid": recipe.version = .hybrid
                default: throw UsageError("--version takes 1, 2 or hybrid")
                }
            case "--piece-length":
                guard let length = Int64(try value(argument)), TorrentRecipe.pieceLengths.contains(length) else {
                    throw UsageError("--piece-length takes a power of two from \(TorrentRecipe.smallestPiece) to \(TorrentRecipe.largestPiece)")
                }
                recipe.pieceLength = length
            // One tier each time.
            case "--tracker": recipe.trackers.append(try value(argument).split(separator: ",").map(String.init))
            case "--web-seed": recipe.webSeeds.append(try value(argument))
            case "--private": recipe.isPrivate = true
            case "--comment": recipe.comment = try value(argument)
            case "--source": recipe.sourceTag = try value(argument)
            case "--include-hidden": recipe.includesHiddenFiles = true
            case "--magnet": printsMagnet = true
            default:
                guard !argument.hasPrefix("--") else { throw UsageError("unknown option \(argument)") }
                guard source == nil else { throw UsageError("only one file or folder is allowed") }
                source = argument
            }
        }
        guard let source else { throw UsageError("torrent create needs a file or folder") }
        recipe.source = URL(filePath: source).standardizedFileURL
        self.recipe = recipe
    }
}

enum CreateCommand {
    static func run(_ options: CreateOptions) async -> Int32 {
        let task = Task { try await TorrentCreator.create(options.recipe) { fraction in
            if isatty(STDERR_FILENO) == 1 { FileHandle.standardError.write(Data("\r\(Int(fraction * 100))%".utf8)) }
        } }
        signal(SIGINT, SIG_IGN)
        let interrupt = DispatchSource.makeSignalSource(signal: SIGINT)
        interrupt.setEventHandler { task.cancel() }
        interrupt.resume()
        defer { interrupt.cancel() }
        do {
            let torrent = try await task.value
            if isatty(STDERR_FILENO) == 1 { FileHandle.standardError.write(Data("\r    \r".utf8)) }
            let output = URL(filePath: options.output ?? torrent.name + ".torrent", directoryHint: .notDirectory)
            // Never replaces anything.
            do { try torrent.data.write(to: output, options: .withoutOverwriting) } catch { throw TorrentCreationError.cannotWrite }
            print("file: \(output.path(percentEncoded: false))")
            if let hash = torrent.state.infoHashV1 { print("info-hash v1: \(hash)") }
            if let hash = torrent.state.infoHashV2 { print("info-hash v2: \(hash)") }
            print("pieces: \(torrent.state.pieceCount) of \(torrent.state.pieceLength) bytes")
            if options.printsMagnet { print("magnet: \(torrent.magnet)") }
            return EXIT_SUCCESS
        } catch {
            let text = (error as? TorrentCreationError)?.message ?? (error is CancellationError ? "Cancelled." : "\(type(of: error))")
            FileHandle.standardError.write(Data("macdm-cli: \(text)\n".utf8))
            return EXIT_FAILURE
        }
    }
}
