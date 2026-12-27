import Foundation
import Synchronization
import Testing
@testable import MacDMModels
@testable import MacDMStore

@Suite struct ToolLocatorTests {
    /// Records what was run and answers from a table of `path -> output`.
    final class FakeSystem: Sendable {
        let calls = Mutex<[[String]]>([])
        let outputs: [String: String]
        let executables: Set<String>

        init(outputs: [String: String], executables: Set<String>? = nil) {
            self.outputs = outputs
            self.executables = executables ?? Set(outputs.keys)
        }

        func locator(bundled: [ExternalTool: String] = [:]) -> ToolLocator {
            ToolLocator(
                run: { executable, arguments, _ in
                    self.calls.withLock { $0.append([executable] + arguments) }
                    return self.outputs[executable]
                },
                bundled: bundled,
                isExecutable: { self.executables.contains($0) })
        }

        var ran: [String] { calls.withLock { $0.map { $0[0] } } }
    }

    @Test func theToolTheAppCarriesComesBeforeAnInstalledOneAndAfterTheOwnersChoice() async {
        let system = FakeSystem(outputs: [
            "/custom/7zz": "7-Zip (z) 25.00\n",
            "/Applications/MacDM.app/Contents/MacOS/7zz": "\n7-Zip (z) 26.06 (arm64)\n",
            "/opt/homebrew/bin/7zz": "7-Zip (z) 26.06\n",
        ])
        let carried: [ExternalTool: String] = [.sevenZip: "/Applications/MacDM.app/Contents/MacOS/7zz"]
        let locator = system.locator(bundled: carried)
        #expect(await locator.locate(.sevenZip, preferredPath: nil)?.path == "/Applications/MacDM.app/Contents/MacOS/7zz")
        #expect(await locator.locate(.sevenZip, preferredPath: "/custom/7zz")?.path == "/custom/7zz")
        // A carried tool that is gone (a damaged bundle) does not hide the installed one.
        let damaged = FakeSystem(outputs: ["/opt/homebrew/bin/7zz": "7-Zip (z) 26.06\n"]).locator(bundled: carried)
        #expect(await damaged.locate(.sevenZip, preferredPath: nil)?.path == "/opt/homebrew/bin/7zz")
        // Outside the app there is nothing carried.
        #expect(ToolLocator.bundledTools(in: Bundle(for: FakeSystem.self)).isEmpty)
    }

    @Test func thePreferredPathWinsAndItsVersionIsTheFirstLine() async {
        let system = FakeSystem(outputs: [
            "/custom/ffmpeg": "\n  ffmpeg version 8.0 Copyright\nbuilt with clang\n",
            "/opt/homebrew/bin/ffmpeg": "ffmpeg version 7.1\n",
        ])
        let found = await system.locator().locate(.ffmpeg, preferredPath: "/custom/ffmpeg")
        #expect(found == ToolLocation(path: "/custom/ffmpeg", version: "ffmpeg version 8.0 Copyright"))
        #expect(system.calls.withLock { $0 } == [["/custom/ffmpeg", "-version"]])
    }

    @Test func aBrokenPreferredPathFallsThroughInOrder() async {
        let system = FakeSystem(
            outputs: ["/usr/local/bin/ffmpeg": "ffmpeg version 7.1\n"],
            executables: ["/custom/ffmpeg", "/opt/homebrew/bin/ffmpeg", "/usr/local/bin/ffmpeg"])
        let found = await system.locator().locate(.ffmpeg, preferredPath: "/custom/ffmpeg")
        #expect(found?.path == "/usr/local/bin/ffmpeg")
        #expect(system.ran == ["/custom/ffmpeg", "/opt/homebrew/bin/ffmpeg", "/usr/local/bin/ffmpeg"])
    }

    @Test func theLoginPathIsReadOnceAndOnlyWhenNeeded() async {
        let system = FakeSystem(
            outputs: [
                "/bin/zsh": "welcome banner\nrelative:/tools/bin:/opt/homebrew/bin:/tools/bin:.\n",
                "/tools/bin/unar": "v1.10.8\n",
                "/opt/homebrew/bin/7zz": "\n7-Zip (z) 26.06 (arm64)\n",
            ],
            executables: ["/tools/bin/unar", "/opt/homebrew/bin/7zz"])
        let locator = system.locator()
        #expect(await locator.locate(.sevenZip, preferredPath: nil)?.version == "7-Zip (z) 26.06 (arm64)")
        #expect(!system.ran.contains("/bin/zsh"))
        #expect(await locator.locate(.unar, preferredPath: "") == ToolLocation(path: "/tools/bin/unar", version: "v1.10.8"))
        #expect(await locator.locate(.ffprobe, preferredPath: nil) == nil)
        #expect(system.ran.filter { $0 == "/bin/zsh" }.count == 1)
        #expect(system.calls.withLock { $0 }.contains(["/bin/zsh", "-lc", "echo $PATH"]))
    }

    @Test func pathsThatAreNotAbsoluteAreNeverRun() async {
        let system = FakeSystem(
            outputs: ["ffmpeg": "x", "./ffmpeg": "x", "relative/ffmpeg": "x", "/bin/zsh": ".:relative\n"],
            executables: ["ffmpeg", "./ffmpeg", "relative/ffmpeg"])
        #expect(await system.locator().locate(.ffmpeg, preferredPath: "ffmpeg") == nil)
        #expect(system.ran == ["/bin/zsh"])
        #expect(ToolLocator.directories(inLoginOutput: "") == [])
    }

    @Test func dittoNeedsNoVersionRun() async {
        let system = FakeSystem(outputs: [:], executables: ["/usr/bin/ditto"])
        #expect(await system.locator().locate(.ditto, preferredPath: nil) == ToolLocation(path: "/usr/bin/ditto"))
        #expect(system.ran.isEmpty)
    }

    @Test func everyToolHasItsPlaces() {
        for tool in ExternalTool.allCases {
            #expect(!ToolLocator.fixedDirectories(for: tool).isEmpty)
        }
        #expect(ToolLocator.versionLine("\n\n") == nil)
        #expect(ToolLocator.versionLine(String(repeating: "v", count: 500))?.count == 200)
    }

    // The real runner, against programs every Mac has.

    @Test func theRealRunnerFindsBsdtar() async {
        let found = await ToolLocator().locate(.bsdtar, preferredPath: nil)
        #expect(found?.path == "/usr/bin/bsdtar")
        #expect(found?.version?.hasPrefix("bsdtar") == true)
    }

    @Test func theRealRunnerReportsFailureAndStopsAProgramThatRunsTooLong() async {
        #expect(await ToolLocator.runProcess("/usr/bin/false", [], .seconds(2)) == nil)
        #expect(await ToolLocator.runProcess("/no/such/program", [], .seconds(2)) == nil)
        #expect(await ToolLocator.runProcess("/bin/echo", ["a b", "$HOME"], .seconds(2)) == "a b $HOME\n")
        let start = ContinuousClock.now
        #expect(await ToolLocator.runProcess("/bin/sleep", ["1200"], .milliseconds(200)) == nil)
        // Far less than the program would take, and enough for a busy Mac.
        #expect(ContinuousClock.now - start < .seconds(600))
    }
}
