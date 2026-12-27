import Foundation
import MacDMModels

let arguments = Array(CommandLine.arguments.dropFirst())
do {
    let command = try CLICommand(arguments)
    if case .help = command {
        print(CLICommand.usage)
        exit(EXIT_SUCCESS)
    }
    switch command {
    case .importPreview(let stateFile): exit(await ImportCommands.preview(stateFile: stateFile))
    case .metaDump(let metaFile): exit(ImportCommands.dump(metaFile: metaFile))
    default: break
    }
    // Each work package replaces its case with a call into the core.
    print("\(command.name): not implemented (\(command.workPackage))")
    exit(EXIT_FAILURE)
} catch {
    FileHandle.standardError.write(Data("macdm-cli: \(error)\n\n\(CLICommand.usage)\n".utf8))
    exit(EX_USAGE)
}
