import Foundation
import MacDMModels
import Testing
@testable import MacDMPost

/// What an extractor could do if an archive took it over. The test's folder plays the owner's home.
@Suite struct SandboxTests {
    private func extractor(_ kind: Extractor.Kind, _ path: String, in world: ArchiveWorld) -> Extractor {
        Extractor(kind: kind, path: path, clock: ContinuousClock(), home: world.temporary.url.path(percentEncoded: false))
    }

    private func staging(_ world: ArchiveWorld) throws -> (staging: String, content: String) {
        let staging = try #require(ExtractedTree.realPath(world.downloads.path(percentEncoded: false))) + "/staging"
        try FileManager.default.createDirectory(atPath: staging + "/content", withIntermediateDirectories: true)
        return (staging, staging + "/content")
    }

    @Test func aToolCanNeitherReadTheHomeNorStartAProgram() async throws {
        let world = try ArchiveWorld()
        let secret = try world.write("secret", Data("hush\n".utf8)).path(percentEncoded: false)
        let archive = world.downloads.appending(path: "a.7z")
        try Data("packed\n".utf8).write(to: archive)
        let tool = try world.write("tool", Data("""
        #!/bin/bash
        exec 2>/dev/null
        read own < '\(archive.path(percentEncoded: false))'; echo "archive: $own"
        read text < '\(secret)'; echo "secret: $text"
        echo "folder:" '\(world.work.path(percentEncoded: false))'/*
        echo "echo: $(/bin/echo started)"
        echo "shell: $(/bin/bash -c 'echo started')"
        /usr/bin/true && echo "true: started"
        exit 0
        """.utf8)).path(percentEncoded: false)
        chmod(tool, 0o755)
        let source = try #require(ArchiveSource.locate(archive))
        let result = try await extractor(.sevenZip, tool, in: world).run(
            tool, [], password: "", reading: source.volumes.map { $0.path(percentEncoded: false) }, directory: "/")
        #expect(result.text.split(separator: "\n") == [
            "archive: packed", "secret: ", "folder: \(world.work.path(percentEncoded: false))/*", "echo: ", "shell: "])
    }

    @Test(arguments: [("s.7z", Extractor.Kind.sevenZip), ("t.tar.gz", .bsdtar), ("z.zip", .ditto), ("z.zip", .sevenZip), ("q?.zip", .sevenZip)])
    func theRealToolsStillWork(_ name: String, _ kind: Extractor.Kind) async throws {
        guard kind != .sevenZip || hasSevenZip else { return }
        let world = try ArchiveWorld()
        let data = world.data(300_000)
        try world.write("src/a.bin", data)
        var volumes = [name]
        switch name {
        case "s.7z":
            try await world.sevenZip(["a", "-psecret", "-mhe=on", "-v100k", name, "./src/a.bin"])
            volumes = (1...3).map { "s.7z.00\($0)" }
        case "z.zip", "q?.zip": try await world.tool("/usr/bin/ditto", ["-c", "-k", "--sequesterRsrc", "src", name])
        default: try await world.tool("/usr/bin/bsdtar", ["-czf", name, "-C", "src", "a.bin"])
        }
        for volume in volumes { _ = try world.place(world.work.appending(path: volume)) }
        let source = try #require(ArchiveSource.locate(world.downloads.appending(path: volumes[0])))
        let path = switch kind {
        case .sevenZip: sevenZipPath
        case .ditto: "/usr/bin/ditto"
        default: "/usr/bin/bsdtar"
        }
        let tool = extractor(kind, path, in: world)
        let password = name == "s.7z" ? "secret" : ""
        #expect(try await tool.list(source, password: password).entries?.contains { $0.path.hasSuffix("a.bin") } == true)
        try await tool.test(source, password: password) { _ in }
        let (staging, content) = try staging(world)
        #expect(try await tool.extract(source, password: password, into: content, staging: staging, limit: .max) { _ in })
        let found = try FileManager.default.subpathsOfDirectory(atPath: content).first { ($0 as NSString).lastPathComponent == "a.bin" }
        #expect(try Data(contentsOf: URL(filePath: content + "/" + #require(found))) == data)
    }
}
