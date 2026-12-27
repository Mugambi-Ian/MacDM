import Foundation
import MacDMModels
import MacDMStore
import Security

/// The pairing token and its file (spec/07 section 3 item 2). Never log a value of this type;
/// its description does not contain the token.
struct CaptureToken: Sendable, CustomStringConvertible, CustomReflectable {
    /// 32 bytes in base64url without padding.
    static let length = 43

    let value: String
    var description: String { "CaptureToken" }
    var customMirror: Mirror { Mirror(self, children: []) }

    /// Reads the token, or creates it when the file is missing or is not one of ours.
    static func loadOrCreate(at file: URL) throws(CaptureServerError) -> CaptureToken {
        if let existing = try read(file) { return existing }
        return try create(at: file)
    }

    static func create(at file: URL) throws(CaptureServerError) -> CaptureToken {
        var bytes = [UInt8](repeating: 0, count: 32)
        guard SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes) == errSecSuccess else { throw .tokenUnavailable }
        let value = Data(bytes).base64EncodedString()
            .replacing("+", with: "-").replacing("/", with: "_").replacing("=", with: "")
        do {
            try FileManager.default.createDirectory(
                at: file.deletingLastPathComponent(), withIntermediateDirectories: true,
                attributes: [.posixPermissions: 0o700])
            try AtomicFile.write(Data(value.utf8), to: file, permissions: 0o600)
        } catch {
            throw .tokenUnavailable
        }
        return CaptureToken(value: value)
    }

    /// Constant time for any input of the right length; the length is public.
    func matches(_ candidate: String) -> Bool {
        let expected = Array(value.utf8), given = Array(candidate.utf8)
        guard expected.count == given.count else { return false }
        var difference: UInt8 = 0
        for index in expected.indices { difference |= expected[index] ^ given[index] }
        return difference == 0
    }

    /// nil: no usable token there. Throws when there may be one that cannot be read, so that a
    /// passing fault does not break the pairing.
    private static func read(_ file: URL) throws(CaptureServerError) -> CaptureToken? {
        let descriptor = open(file.path(percentEncoded: false), O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard descriptor >= 0 else {
            // A symbolic link is replaced, not followed.
            if errno == ENOENT || errno == ELOOP { return nil }
            throw .tokenUnavailable
        }
        defer { close(descriptor) }
        var info = stat()
        guard fstat(descriptor, &info) == 0 else { throw .tokenUnavailable }
        guard info.st_mode & S_IFMT == S_IFREG else { return nil }
        if info.st_mode & 0o7777 != 0o600, fchmod(descriptor, 0o600) != 0 { throw .tokenUnavailable }
        var bytes = [UInt8](repeating: 0, count: length + 2)
        let count = Darwin.read(descriptor, &bytes, bytes.count)
        guard count >= 0 else { throw .tokenUnavailable }
        guard count == length else { return nil }
        let value = String(decoding: bytes.prefix(count), as: UTF8.self)
        guard value.utf8.allSatisfy({ isBase64URL($0) }) else { return nil }
        return CaptureToken(value: value)
    }

    private static func isBase64URL(_ byte: UInt8) -> Bool {
        switch byte {
        case 0x30...0x39, 0x41...0x5A, 0x61...0x7A, UInt8(ascii: "-"), UInt8(ascii: "_"): true
        default: false
        }
    }
}
