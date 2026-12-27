import Foundation
import MacDMModels
import Testing
@testable import MacDM

private struct Folders {
    let root: URL
    let installer: ExtensionInstaller

    init() throws {
        root = URL.temporaryDirectory.appending(path: "macdm-ext-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        installer = ExtensionInstaller(source: root.appending(path: "bundle", directoryHint: .isDirectory),
                                       destination: root.appending(path: "data/WebExtension", directoryHint: .isDirectory))
    }

    func write(_ text: String, to path: String) throws {
        let url = root.appending(path: path)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(text.utf8).write(to: url)
    }

    func bundle(version: String) throws {
        try write(#"{"version":"\#(version)"}"#, to: "bundle/manifest.json")
    }

    func exists(_ path: String) -> Bool {
        FileManager.default.fileExists(atPath: root.appending(path: path).path(percentEncoded: false))
    }

    func remove() { try? FileManager.default.removeItem(at: root) }
}

struct ExtensionInstallerTests {
    @Test func versionsCompareNumerically() {
        #expect(ExtensionInstaller.isNewer([1, 10], than: [1, 9]))
        #expect(ExtensionInstaller.isNewer([1, 0, 1], than: [1]))
        #expect(!ExtensionInstaller.isNewer([1, 0, 0], than: [1]))
        #expect(!ExtensionInstaller.isNewer([1, 9], than: [2]))
        #expect(ExtensionInstaller.parse("1.2.3") == [1, 2, 3])
        for bad in ["", "1.", "a", "1.-2", "1.2.3.4.5", "9999999999"] {
            #expect(ExtensionInstaller.parse(bad) == nil, "\(bad)")
        }
    }

    @Test func copiesTheFolderWithoutItsTests() throws {
        let folders = try Folders()
        defer { folders.remove() }
        try folders.bundle(version: "1.0.0")
        try folders.write("x", to: "bundle/lib/api.js")
        try folders.write("x", to: "bundle/tests/run.js")
        #expect(try folders.installer.installIfNewer() == .installed("1.0.0"))
        #expect(folders.exists("data/WebExtension/lib/api.js"))
        #expect(!folders.exists("data/WebExtension/tests"))
    }

    @Test func replacesOnlyForANewerVersion() throws {
        let folders = try Folders()
        defer { folders.remove() }
        try folders.bundle(version: "1.0.0")
        try folders.installer.installIfNewer()
        try folders.write("x", to: "data/WebExtension/old.js")
        #expect(try folders.installer.installIfNewer() == .upToDate)
        try folders.bundle(version: "0.9")
        #expect(try folders.installer.installIfNewer() == .upToDate)
        #expect(folders.exists("data/WebExtension/old.js"))
        try folders.bundle(version: "1.0.1")
        #expect(try folders.installer.installIfNewer() == .installed("1.0.1"))
        #expect(!folders.exists("data/WebExtension/old.js"))
        #expect(ExtensionInstaller.version(of: folders.installer.destination) == [1, 0, 1])
    }

    @Test func replacesAnUnreadableInstallation() throws {
        let folders = try Folders()
        defer { folders.remove() }
        try folders.bundle(version: "1.0")
        try folders.write("not json", to: "data/WebExtension/manifest.json")
        #expect(try folders.installer.installIfNewer() == .installed("1.0"))
    }

    @Test func refusesAMissingBundle() throws {
        let folders = try Folders()
        defer { folders.remove() }
        #expect(throws: ExtensionInstaller.Failure.noBundledExtension) { try folders.installer.installIfNewer() }
        #expect(!folders.exists("data/WebExtension"))
    }

    @Test func detectsBrowsersThroughTheLookup() {
        var asked: [String] = []
        let found = ChromiumBrowser.installed { identifier in
            asked.append(identifier)
            return ["com.brave.Browser", "company.thebrowser.Browser"].contains(identifier)
                ? URL(filePath: "/nonexistent/Browser.app") : nil
        }
        #expect(found == [.brave, .arc])
        #expect(asked == ["com.google.Chrome", "com.brave.Browser", "com.microsoft.edgemac", "company.thebrowser.Browser"])
        #expect(ChromiumBrowser.installed { _ in nil }.isEmpty)
    }

    /// The app that hosts these tests carries the Chromium folder and the Safari extension.
    @Test func theAppBundlesBothExtensions() throws {
        let resources = try #require(Bundle.main.resourceURL)
        let chromium = resources.appending(path: "WebExtension", directoryHint: .isDirectory)
        #expect(ExtensionInstaller.version(of: chromium) != nil)
        #expect(!FileManager.default.fileExists(atPath: chromium.appending(path: "tests").path(percentEncoded: false)))
        let plugins = try #require(Bundle.main.builtInPlugInsURL)
        let appex = try #require(Bundle(url: plugins.appending(path: "MacDMSafari.appex")))
        #expect(appex.bundleIdentifier == ExtensionInstaller.safariExtensionIdentifier)
        let safari = try #require(appex.resourceURL)
        #expect(ExtensionInstaller.version(of: safari) != nil)
        for path in ["background.js", "lib/match.js", "icons/icon16.png"] {
            #expect(FileManager.default.fileExists(atPath: safari.appending(path: path).path(percentEncoded: false)), "\(path)")
        }
    }
}
