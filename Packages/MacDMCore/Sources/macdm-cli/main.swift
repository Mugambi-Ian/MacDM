import Foundation
import MacDMModels

let arguments = Array(CommandLine.arguments.dropFirst())
do {
    let command = try CLICommand(arguments)
    switch command {
    case .help:
        print(CLICommand.usage)
        exit(EXIT_SUCCESS)
    case .get(let options): exit(await DownloadCommand.get(options))
    case .resume(let sidecar): exit(await DownloadCommand.resume(sidecar: sidecar))
    case .importPreview(let stateFile): exit(await ImportCommands.preview(stateFile: stateFile))
    case .createTorrent(let options): exit(await CreateCommand.run(options))
    case .metaDump(let metaFile): exit(ImportCommands.dump(metaFile: metaFile))
    }
} catch {
    FileHandle.standardError.write(Data("macdm-cli: \(error)\n\n\(CLICommand.usage)\n".utf8))
    exit(EX_USAGE)
}
