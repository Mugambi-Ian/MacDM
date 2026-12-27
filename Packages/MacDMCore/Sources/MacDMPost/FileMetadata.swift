import CoreServices
import Foundation
import MacDMModels

/// What macOS records about a downloaded file (spec/09 section 3 step 4).
enum FileMetadata {
    static let whereFromsName = "com.apple.metadata:kMDItemWhereFroms"
    static let agentName = "MacDM"

    /// Returns a sentence for each thing that could not be set. Some volumes cannot hold these, and
    /// that is no reason to fail a finished download.
    static func apply(to file: URL, source: URL?, referrer: URL?, modified: Date?) -> [String] {
        var problems: [String] = []
        let source = publicForm(source)
        let referrer = publicForm(referrer)

        do {
            try setQuarantine(file, source: source, referrer: referrer)
        } catch {
            problems.append("The file could not be marked as downloaded, so macOS will not check it before opening.")
        }
        if let source, !setWhereFroms(file, [source, referrer].compactMap { $0?.absoluteString }) {
            problems.append("Where the file came from could not be recorded.")
        }
        if let modified {
            do {
                try FileManager.default.setAttributes([.modificationDate: modified],
                                                      ofItemAtPath: file.path(percentEncoded: false))
            } catch {
                problems.append("The file's date could not be set.")
            }
        }
        return problems
    }

    /// Web addresses only, without `user:password@`. The query string stays, as Safari keeps it.
    private static func publicForm(_ url: URL?) -> URL? {
        guard let url, url.isWebURL else { return nil }
        return url.separatingUserInfo().url
    }

    private static func setQuarantine(_ file: URL, source: URL?, referrer: URL?) throws {
        var properties: [String: Any] = [
            kLSQuarantineAgentNameKey as String: agentName,
            kLSQuarantineTypeKey as String: kLSQuarantineTypeWebDownload as String,
        ]
        if let source { properties[kLSQuarantineDataURLKey as String] = source }
        if let referrer { properties[kLSQuarantineOriginURLKey as String] = referrer }
        var values = URLResourceValues()
        values.quarantineProperties = properties
        var file = file
        try file.setResourceValues(values)
    }

    private static func setWhereFroms(_ file: URL, _ addresses: [String]) -> Bool {
        guard let data = try? PropertyListSerialization.data(fromPropertyList: addresses, format: .binary, options: 0)
        else { return false }
        return data.withUnsafeBytes { bytes in
            setxattr(file.path(percentEncoded: false), whereFromsName, bytes.baseAddress, bytes.count, 0, XATTR_NOFOLLOW) == 0
        }
    }

    /// The three date forms HTTP allows. nil for anything else.
    static func httpDate(_ text: String) -> Date? {
        guard text.utf8.count <= 64 else { return nil }
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(identifier: "GMT")
        for format in ["EEE, dd MMM yyyy HH:mm:ss zzz", "EEEE, dd-MMM-yy HH:mm:ss zzz", "EEE MMM d HH:mm:ss yyyy"] {
            formatter.dateFormat = format
            if let date = formatter.date(from: text.trimmingCharacters(in: .whitespaces)) { return date }
        }
        return nil
    }
}
