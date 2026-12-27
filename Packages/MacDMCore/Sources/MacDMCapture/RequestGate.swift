import Foundation

/// The checks on who is asking (spec/07 section 3 items 3 to 5). Pure; nothing here needs the token.
enum RequestGate {
    enum Verdict: Equatable {
        case refused
        /// `origin` is set when an extension named itself.
        case passed(origin: String?)
    }

    static func check(_ head: HTTPRequestHead, port: Int) -> Verdict {
        // Defeats DNS rebinding: a page on evil.example that resolves to 127.0.0.1 still says so here.
        guard let host = head["host"], ["127.0.0.1:\(port)", "localhost:\(port)", "[::1]:\(port)"].contains(host)
        else { return .refused }

        if let origin = head["origin"] {
            return isExtensionOrigin(origin) ? .passed(origin: origin) : .refused
        }
        // Images, scripts, frames, and links on a web page send no Origin. They could never carry the
        // token, but ten of them would trip the failed-token lock-out and shut the extension out.
        // `none` is an address the owner typed.
        if let mode = head["sec-fetch-mode"], mode != "cors", head["sec-fetch-site"] != "none" { return .refused }
        return .passed(origin: nil)
    }

    /// The scheme followed by a bare identifier: safe to echo in a header.
    static func isExtensionOrigin(_ origin: String) -> Bool {
        for scheme in ["chrome-extension://", "safari-web-extension://"] where origin.hasPrefix(scheme) {
            let id = origin.utf8.dropFirst(scheme.utf8.count)
            return (1...64).contains(id.count) && id.allSatisfy {
                Ascii.isDigit($0) || (0x41...0x5A).contains($0) || (0x61...0x7A).contains($0) || $0 == UInt8(ascii: "-")
            }
        }
        return false
    }
}

/// Both limits of spec/07 section 3 item 7. Times are readings of the injected clock.
struct RateLimiter: Sendable {
    static let window = Duration.seconds(60)
    static let maximumRequests = 60
    static let maximumFailures = 10

    /// Within the last window, oldest first; never longer than the maximum.
    private var requests: [Duration] = []
    private var failures: [Duration] = []
    private var lockedUntil: Duration?

    /// False: answer 429. A refused request does not use up the allowance.
    mutating func admit(at now: Duration) -> Bool {
        if let until = lockedUntil {
            guard now >= until else { return false }
            lockedUntil = nil
        }
        requests.removeAll { now - $0 >= Self.window }
        guard requests.count < Self.maximumRequests else { return false }
        requests.append(now)
        return true
    }

    /// Returns true when this failure starts a lock-out.
    mutating func recordFailure(at now: Duration) -> Bool {
        failures.removeAll { now - $0 >= Self.window }
        failures.append(now)
        guard failures.count >= Self.maximumFailures else { return false }
        failures = []
        lockedUntil = now + Self.window
        return true
    }
}
