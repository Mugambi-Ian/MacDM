import Foundation
import MacDMModels
import MacDMTestSupport
import Security
import Testing

@testable import MacDMStore

@Suite struct SecretStoreTests {
    private func exercise(_ store: any SecretStoring) throws {
        let id = UUID()
        let keys: [SecretKey] = [.jobCookie(id), .jobAuthorization(id), .jobPassword(id),
                                 .proxyPassword, .webhookURL, .archivePassword(setID: "set.one")]
        defer { for key in keys { try? store.set(nil, for: key) } }
        for key in keys {
            #expect(try store.get(key) == nil)
            try store.set("first", for: key)
            try store.set("second ✓", for: key)
            #expect(try store.get(key) == "second ✓")
        }
        try store.removeAll(forJob: id)
        for key in SecretKey.all(forJob: id) { #expect(try store.get(key) == nil) }
        #expect(try store.get(.proxyPassword) == "second ✓")
        try store.set(nil, for: .proxyPassword)
        try store.set(nil, for: .proxyPassword)
        #expect(try store.get(.proxyPassword) == nil)
    }

    @Test func fileStoreSetsGetsAndDeletes() throws {
        let temp = try TemporaryDirectory()
        try exercise(FileSecretStore(paths: temp.paths))
        #expect(try mode(temp.paths.secretsFile) == 0o600)
        #expect(try mode(temp.paths.dataDirectory) == 0o700)
    }

    @Test func fileStoreSetsAsideADamagedFile() throws {
        let temp = try TemporaryDirectory()
        try write("{", to: temp.paths.secretsFile)
        let store = FileSecretStore(paths: temp.paths)
        #expect(throws: (any Error).self) { try store.get(.proxyPassword) }
        try store.set("value", for: .proxyPassword)
        #expect(try store.get(.proxyPassword) == "value")
        #expect(names(in: temp.paths.dataDirectory).contains { $0.hasPrefix("secrets.corrupt-") })
    }

    /// Uses the login keychain under a service name of its own, and removes what it adds. The items
    /// are read by the process that made them, so there is no prompt.
    @Test func keychainStoreSetsGetsAndDeletes() throws {
        try exercise(KeychainSecretStore(service: "local.macdm.tests.\(UUID().uuidString)"))
    }

    @Test func switchingToTheKeychainMovesEntriesOnce() throws {
        let temp = try TemporaryDirectory()
        let paths = temp.paths
        let file = FileSecretStore(paths: paths)
        let id = UUID()
        try file.set("cookie", for: .jobCookie(id))
        try file.set("hook", for: .webhookURL)
        let keychain = MemorySecretStore()

        let adHoc = try SecretStores.select(paths: paths, stablySigned: false, keychain: keychain)
        #expect(adHoc is FileSecretStore)
        #expect(try keychain.get(.webhookURL) == nil)

        let signed = try SecretStores.select(paths: paths, stablySigned: true, keychain: keychain)
        #expect(signed is MemorySecretStore)
        #expect(try signed.get(.jobCookie(id)) == "cookie")
        #expect(try signed.get(.webhookURL) == "hook")
        #expect(!exists(paths.secretsFile))
    }

    @Test func migrationKeepsEntriesItCannotName() throws {
        let temp = try TemporaryDirectory()
        try write("{\"later.kind\":\"a\",\"proxy.password\":\"b\"}", to: temp.paths.secretsFile)
        let keychain = MemorySecretStore()
        _ = try SecretStores.select(paths: temp.paths, stablySigned: true, keychain: keychain)
        #expect(try keychain.get(.proxyPassword) == "b")
        #expect(try FileSecretStore(paths: temp.paths).entries() == ["later.kind": "a"])
    }

    @Test func failedMigrationKeepsTheFile() throws {
        struct Refusing: SecretStoring {
            func get(_ key: SecretKey) throws -> String? { nil }
            func set(_ value: String?, for key: SecretKey) throws { throw StoreError.keychain(errSecAuthFailed) }
            func removeAll(forJob id: Job.ID) throws {}
        }
        let temp = try TemporaryDirectory()
        try FileSecretStore(paths: temp.paths).set("b", for: .proxyPassword)
        #expect(throws: (any Error).self) {
            _ = try SecretStores.select(paths: temp.paths, stablySigned: true, keychain: Refusing())
        }
        #expect(try FileSecretStore(paths: temp.paths).get(.proxyPassword) == "b")
    }

    @Test func onlyACertificateSignatureCountsAsStable() throws {
        let adHoc = SecCodeSignatureFlags.adhoc.rawValue
        #expect(SecretStores.isStable([kSecCodeInfoFlags: NSNumber(value: 0), kSecCodeInfoCertificates: ["c"]]))
        #expect(!SecretStores.isStable([kSecCodeInfoFlags: NSNumber(value: adHoc), kSecCodeInfoCertificates: ["c"]]))
        #expect(!SecretStores.isStable([:]))
        // The test runner is Apple's or ad-hoc signed; either way the inspection must succeed.
        _ = try SecretStores.isStablySigned()
    }
}

/// S11. Activating the running copy needs AppKit and belongs to the app; the store's part is the lock.
@Suite struct SingleInstanceTests {
    /// Tries the lock from another process. 0: it got it.
    private func otherProcessLocks(_ file: URL) async throws -> Int32 {
        let process = Process()
        process.executableURL = URL(filePath: "/usr/bin/python3")
        process.arguments = ["-I", "-c", """
            import fcntl, sys
            f = open(sys.argv[1], "a")
            try:
                fcntl.flock(f, fcntl.LOCK_EX | fcntl.LOCK_NB)
            except BlockingIOError:
                sys.exit(3)
            """, file.path(percentEncoded: false)]
        try await runToExit(process)
        return process.terminationStatus
    }

    @Test func s11_secondInstanceIsRefused() async throws {
        let temp = try TemporaryDirectory()
        var first = try SingleInstanceLock(paths: temp.paths)
        #expect(first != nil)
        #expect(try SingleInstanceLock(paths: temp.paths) == nil)
        #expect(try await otherProcessLocks(temp.paths.lockFile) == 3)
        #expect(try mode(temp.paths.dataDirectory) == 0o700)

        first = nil
        #expect(try await otherProcessLocks(temp.paths.lockFile) == 0)
        #expect(try SingleInstanceLock(paths: temp.paths) != nil)
    }
}
