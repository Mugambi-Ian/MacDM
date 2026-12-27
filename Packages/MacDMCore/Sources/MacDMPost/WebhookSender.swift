import Foundation
import MacDMModels

/// Where a webhook may be sent (spec/09 section 6.3).
public enum WebhookAddress {
    /// `https` anywhere; plain `http` only to this Mac or to an address on a private network, written
    /// as an address. A name other than `localhost` could resolve anywhere, so it needs `https`.
    /// nil for anything else, including an address that carries a user name or password.
    public static func url(_ text: String) -> URL? {
        let text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard text.utf8.count <= 4_096, let url = URL(string: text),
              let host = url.host(percentEncoded: false), !host.isEmpty,
              url.user() == nil, url.password() == nil else { return nil }
        switch url.scheme?.lowercased() {
        case "https": return url
        case "http": return isLocal(host) ? url : nil
        default: return nil
        }
    }

    /// Strict forms only: `inet_pton` accepts neither `2130706433` nor `0x7f.1`.
    static func isLocal(_ host: String) -> Bool {
        let host = host.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: "[]"))
        if host == "localhost" || host.hasSuffix(".localhost") { return true }
        var four = in_addr()
        if inet_pton(AF_INET, host, &four) == 1 {
            return isLocal(withUnsafeBytes(of: &four) { Array($0) })
        }
        var six = in6_addr()
        guard inet_pton(AF_INET6, host, &six) == 1 else { return false }
        let bytes = withUnsafeBytes(of: &six) { Array($0) }
        if bytes == [UInt8](repeating: 0, count: 15) + [1] { return true }
        // IPv4 written as IPv6.
        if bytes.prefix(12).elementsEqual([UInt8](repeating: 0, count: 10) + [0xff, 0xff]) {
            return isLocal(Array(bytes.suffix(4)))
        }
        return bytes[0] & 0xfe == 0xfc || (bytes[0] == 0xfe && bytes[1] & 0xc0 == 0x80)
    }

    private static func isLocal(_ a: [UInt8]) -> Bool {
        a[0] == 127 || a[0] == 10 || (a[0] == 172 && (16...31).contains(a[1])) || (a[0] == 192 && a[1] == 168)
            || (a[0] == 169 && a[1] == 254)
    }
}

/// The body that is posted. It holds no address beyond the host, no header, and no secret.
struct WebhookPayload: Encodable, Sendable {
    struct JobInfo: Encodable, Sendable {
        var id: String
        var name: String
        var size: Int64
        var category: String
        var path: String?
        var host: String?
        var startedAt: Date?
        var completedAt: Date?
        var averageBytesPerSecond: Int64?
        var verification: String
    }

    var event: String
    var app = "MacDM"
    var job: JobInfo?

    static func make(_ event: String, job: Job, path: String?, name: String? = nil) -> WebhookPayload {
        let size = max(0, job.totalBytes ?? job.receivedBytes)
        var average: Int64?
        if let started = job.startedAt, let completed = job.completedAt {
            let seconds = completed.timeIntervalSince(started)
            if seconds > 0 { average = Int64(min(Double(size) / seconds, 1e15)) }
        }
        let verification = switch job.verification {
        case .none: "none"
        case .pending: "pending"
        case .passed: "passed"
        case .failed: "failed"
        }
        return WebhookPayload(event: event, job: JobInfo(
            id: job.id.uuidString, name: name ?? job.name, size: size, category: job.category.rawValue, path: path,
            host: job.host, startedAt: job.startedAt, completedAt: job.completedAt, averageBytesPerSecond: average,
            verification: verification))
    }

    func data() throws -> Data {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return try encoder.encode(self)
    }
}

/// `POST` with three attempts, no redirects, no cookies, nothing cached.
struct WebhookSender: Sendable {
    static let timeout: TimeInterval = 10
    static let backoffs: [Duration] = [.seconds(2), .seconds(10)]

    var clock: any Clock<Duration>

    private final class NoRedirects: NSObject, URLSessionTaskDelegate {
        func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                        newRequest request: URLRequest) async -> URLRequest? { nil }
    }

    /// Throws a `JobError` that does not quote the address, which may hold a token.
    func send(_ body: Data, to address: String) async throws {
        guard let url = WebhookAddress.url(address) else {
            throw JobError(code: "webhookAddress",
                           message: "The webhook address must use https, or http to this Mac or a private network address.")
        }
        let configuration = URLSessionConfiguration.ephemeral
        configuration.httpShouldSetCookies = false
        configuration.httpCookieStorage = nil
        configuration.urlCredentialStorage = nil
        configuration.urlCache = nil
        configuration.timeoutIntervalForRequest = Self.timeout
        configuration.timeoutIntervalForResource = Self.timeout
        // Plain http is allowed because it stays local, so no proxy may carry it elsewhere.
        if url.scheme?.lowercased() == "http" { configuration.connectionProxyDictionary = [:] }
        let session = URLSession(configuration: configuration)
        defer { session.invalidateAndCancel() }

        var request = URLRequest(url: url, timeoutInterval: Self.timeout)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("MacDM/1.0 (Macintosh)", forHTTPHeaderField: "User-Agent")
        request.httpBody = body

        var problem = ""
        for attempt in 0...Self.backoffs.count {
            if attempt > 0 { try await clock.sleep(for: Self.backoffs[attempt - 1]) }
            try Task.checkCancellation()
            do {
                // Only the status matters; the reply's body is never read.
                let (bytes, response) = try await session.bytes(for: request, delegate: NoRedirects())
                bytes.task.cancel()
                let status = (response as? HTTPURLResponse)?.statusCode ?? 0
                if (200..<300).contains(status) { return }
                problem = "HTTP \(status)"
            } catch {
                try Task.checkCancellation()
                problem = "error \((error as NSError).code)"
            }
        }
        throw JobError(code: "webhookFailed", message: "The webhook did not accept the message.", detail: problem)
    }
}
