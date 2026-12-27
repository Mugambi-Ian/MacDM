import Foundation

/// Extracted files carry the quarantine mark of their archive (spec/09 section 5.4 step 5).
enum Quarantine {
    static let name = "com.apple.quarantine"

    static func read(_ file: URL) -> Data? {
        let path = file.path(percentEncoded: false)
        let size = getxattr(path, name, nil, 0, 0, 0)
        guard size > 0, size <= 4_096 else { return nil }
        var data = Data(count: size)
        let count = data.withUnsafeMutableBytes { getxattr(path, name, $0.baseAddress, $0.count, 0, 0) }
        return count == size ? data : nil
    }

    /// Never follows a link.
    static func write(_ mark: Data, to path: String) -> Bool {
        mark.withUnsafeBytes { setxattr(path, name, $0.baseAddress, $0.count, 0, XATTR_NOFOLLOW) == 0 }
    }
}
