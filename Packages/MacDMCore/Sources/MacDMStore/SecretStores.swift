import Foundation
import MacDMModels
import Security
import Synchronization

/// Login keychain, service `local.macdm.app`. For builds with a stable signature.
public final class KeychainSecretStore: SecretStoring {
    private let service: String

    public init(service: String = "local.macdm.app") { self.service = service }

    public func get(_ key: SecretKey) throws -> String? {
        var query = item(key)
        query[kSecReturnData] = true
        query[kSecMatchLimit] = kSecMatchLimitOne
        var result: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        if status == errSecItemNotFound { return nil }
        guard status == errSecSuccess, let data = result as? Data else { throw StoreError.keychain(status) }
        return String(data: data, encoding: .utf8)
    }

    public func set(_ value: String?, for key: SecretKey) throws {
        guard let value else {
            let status = SecItemDelete(item(key) as CFDictionary)
            guard status == errSecSuccess || status == errSecItemNotFound else { throw StoreError.keychain(status) }
            return
        }
        let data = Data(value.utf8)
        var status = SecItemUpdate(item(key) as CFDictionary, [kSecValueData: data] as CFDictionary)
        if status == errSecItemNotFound {
            var attributes = item(key)
            attributes[kSecValueData] = data
            status = SecItemAdd(attributes as CFDictionary, nil)
        }
        guard status == errSecSuccess else { throw StoreError.keychain(status) }
    }

    public func removeAll(forJob id: Job.ID) throws {
        for key in SecretKey.all(forJob: id) { try set(nil, for: key) }
    }

    private func item(_ key: SecretKey) -> [CFString: Any] {
        [kSecClass: kSecClassGenericPassword, kSecAttrService: service, kSecAttrAccount: key.account]
    }
}

/// `secrets.json`, mode 0600. For ad-hoc signed builds.
public final class FileSecretStore: SecretStoring {
    private static let sizeLimit = 16 * 1024 * 1024
    private let paths: AppPaths
    private let lock = Mutex(())

    public init(paths: AppPaths) { self.paths = paths }

    public func get(_ key: SecretKey) throws -> String? {
        try lock.withLock { _ in try read()[key.account] }
    }

    public func set(_ value: String?, for key: SecretKey) throws {
        try update { $0[key.account] = value }
    }

    public func removeAll(forJob id: Job.ID) throws {
        try update { values in
            for key in SecretKey.all(forJob: id) { values[key.account] = nil }
        }
    }

    /// Every entry, by account string.
    func entries() throws -> [String: String] {
        try lock.withLock { _ in try read() }
    }

    /// Leaves only `remaining`; with nothing left the file is deleted.
    func replaceAll(with remaining: [String: String]) throws {
        try lock.withLock { _ in
            if remaining.isEmpty {
                try FileManager.default.removeItem(at: paths.secretsFile)
            } else {
                try write(remaining)
            }
        }
    }

    private func update(_ change: (inout [String: String]) -> Void) throws {
        try lock.withLock { _ in
            var values: [String: String]
            do {
                values = try read()
            } catch is DecodingError {
                // Keep the damaged file (still 0600) and start again, so saving keeps working.
                _ = try StoreFiles.quarantine(paths.secretsFile)
                values = [:]
            }
            let before = values
            change(&values)
            if values != before { try write(values) }
        }
    }

    private func read() throws -> [String: String] {
        guard let data = try StoreFiles.read(paths.secretsFile, limit: Self.sizeLimit) else { return [:] }
        chmod(paths.secretsFile.path(percentEncoded: false), 0o600)
        return try MacDMJSON.decoder().decode([String: String].self, from: data)
    }

    private func write(_ values: [String: String]) throws {
        try StoreFiles.prepareDataDirectory(paths)
        try AtomicFile.write(MacDMJSON.encoder().encode(values), to: paths.secretsFile, permissions: 0o600)
    }
}

public enum SecretStores {
    /// Inspects this process's code signature, picks the store, and moves entries from the file to
    /// the keychain once when switching (spec/02 section 6).
    public static func forCurrentProcess(paths: AppPaths) throws -> any SecretStoring {
        try select(paths: paths, stablySigned: isStablySigned(), keychain: KeychainSecretStore())
    }

    static func select(paths: AppPaths, stablySigned: Bool, keychain: any SecretStoring) throws -> any SecretStoring {
        let file = FileSecretStore(paths: paths)
        guard stablySigned else { return file }
        try migrate(file, to: keychain, paths: paths)
        return keychain
    }

    /// The file is removed only after every entry is in the keychain. Entries this build has no key
    /// for stay in the file rather than being lost.
    private static func migrate(_ file: FileSecretStore, to keychain: any SecretStoring, paths: AppPaths) throws {
        guard FileManager.default.fileExists(atPath: paths.secretsFile.path(percentEncoded: false)) else { return }
        var unknown: [String: String] = [:]
        for (account, value) in try file.entries() {
            if let key = SecretKey(account: account) {
                try keychain.set(value, for: key)
            } else {
                unknown[account] = value
            }
        }
        try file.replaceAll(with: unknown)
    }

    /// Signed with a certificate: not ad-hoc, and not unsigned.
    static func isStablySigned() throws -> Bool {
        var code: SecCode?
        var status = SecCodeCopySelf([], &code)
        guard status == errSecSuccess, let code else { throw StoreError.codeSignature(status) }
        var staticCode: SecStaticCode?
        status = SecCodeCopyStaticCode(code, [], &staticCode)
        guard status == errSecSuccess, let staticCode else { throw StoreError.codeSignature(status) }
        var information: CFDictionary?
        status = SecCodeCopySigningInformation(staticCode, SecCSFlags(rawValue: kSecCSSigningInformation), &information)
        guard status == errSecSuccess, let details = information as? [CFString: Any] else {
            throw StoreError.codeSignature(status)
        }
        return isStable(details)
    }

    static func isStable(_ details: [CFString: Any]) -> Bool {
        let flags = (details[kSecCodeInfoFlags] as? NSNumber)?.uint32Value ?? 0
        let certificates = details[kSecCodeInfoCertificates] as? [Any] ?? []
        return flags & SecCodeSignatureFlags.adhoc.rawValue == 0 && !certificates.isEmpty
    }
}
