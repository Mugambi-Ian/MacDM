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
    case .importPreview, .metaDump:
        // Each work package replaces its case with a call into the core.
        print("\(command.name): not implemented (\(command.workPackage))")
        exit(EXIT_FAILURE)
    }
} catch {
    FileHandle.standardError.write(Data("macdm-cli: \(error)\n\n\(CLICommand.usage)\n".utf8))
    exit(EX_USAGE)
}
