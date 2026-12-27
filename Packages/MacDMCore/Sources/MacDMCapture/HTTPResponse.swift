import Foundation

struct HTTPResponse: Sendable, Equatable {
    var status: Int
    var body = Data()
    var extraHeaders: [String] = []
    /// Echoed as the allowed origin. Only ever an extension origin that passed `RequestGate`.
    var origin: String?

    static func json(_ status: Int, _ value: some Encodable) -> HTTPResponse {
        guard let body = try? JSONEncoder().encode(value) else { return .error(500, "internal") }
        return HTTPResponse(status: status, body: body)
    }

    static func error(_ status: Int, _ code: StaticString) -> HTTPResponse {
        HTTPResponse(status: status, body: Data("{\"error\":\"\(code)\"}".utf8))
    }

    var serialised: Data {
        var lines = ["HTTP/1.1 \(status) \(Self.reasons[status] ?? "Status")", "Cache-Control: no-store",
                     "Connection: close", "X-Content-Type-Options: nosniff"]
        // A 204 must not carry a length.
        if status != 204 { lines += ["Content-Type: application/json", "Content-Length: \(body.count)"] }
        if let origin { lines += ["Access-Control-Allow-Origin: \(origin)", "Vary: Origin"] }
        lines += extraHeaders
        return Data((lines.joined(separator: "\r\n") + "\r\n\r\n").utf8) + body
    }

    private static let reasons = [
        200: "OK", 201: "Created", 204: "No Content", 400: "Bad Request", 401: "Unauthorized", 403: "Forbidden",
        404: "Not Found", 405: "Method Not Allowed", 409: "Conflict", 413: "Content Too Large",
        429: "Too Many Requests", 500: "Internal Server Error", 503: "Service Unavailable",
    ]
}
